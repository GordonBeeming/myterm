import Foundation

public enum TerminalAppearance: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case system
    case light
    case dark
}

public enum TerminalTheme: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case system
    case basic
    case solarizedLight
    case solarizedDark
}

public enum TerminalCursorShape: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case block
    case beam
    case underline
}

public enum TerminalLineEditingMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case emacs
    case vi
}

/// Settings keys an earlier build saved that this build reads past and drops on the next save.
/// Keep every removed setting here: without it, an update that removes a setting cannot install,
/// because the incoming app rejects a file holding a key it does not recognise.
enum RetiredSettingsCodingKeys: String, CodingKey {
    /// The companion browser always uses its own web view through the Mac now.
    case companionBrowserMode
    /// The sidebar has one width now.
    case compactSidebar
}

/// The same for settings a workspace or folder could once override, and can no longer.
private enum RetiredOverrideCodingKeys: String, CodingKey {
    case restoresAgentSessions, namesTabsFromAgentSessions
}

/// Where a web link opens when MyTerm is asked to show one.
public enum WebLinkDestination: Codable, Equatable, Hashable, Sendable {
    case myterm
    case systemDefaultBrowser
    /// A named application, so the choice survives the app moving on disk.
    case application(bundleIdentifier: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case bundleIdentifier
    }

    private enum Kind: String, Codable {
        case myterm
        case systemDefaultBrowser
        case application
    }

    /// Decode the persisted schema and record recognized keys so channel recovery can reject newer fields.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decoder.recordKnownKeys(container.allKeys)
        switch (try? container.decode(Kind.self, forKey: .type)) ?? .myterm {
        case .myterm:
            self = .myterm
        case .systemDefaultBrowser:
            self = .systemDefaultBrowser
        case .application:
            guard let bundleIdentifier = try? container.decode(String.self, forKey: .bundleIdentifier),
                  !bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self = .myterm
                return
            }
            self = .application(bundleIdentifier: bundleIdentifier)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .myterm:
            try container.encode(Kind.myterm, forKey: .type)
        case .systemDefaultBrowser:
            try container.encode(Kind.systemDefaultBrowser, forKey: .type)
        case .application(let bundleIdentifier):
            try container.encode(Kind.application, forKey: .type)
            try container.encode(bundleIdentifier, forKey: .bundleIdentifier)
        }
    }

    public var opensInMyTerm: Bool { self == .myterm }
}

public enum TerminalShell: Codable, Equatable, Hashable, Sendable {
    case loginShell
    case custom(path: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case path
    }

    private enum Kind: String, Codable {
        case loginShell
        case custom
    }

    /// Decode the persisted schema and record recognized keys so channel recovery can reject newer fields.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decoder.recordKnownKeys(container.allKeys)
        switch (try? container.decode(Kind.self, forKey: .type)) ?? .loginShell {
        case .loginShell:
            self = .loginShell
        case .custom:
            guard let path = try? container.decode(String.self, forKey: .path),
                  !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                self = .loginShell
                return
            }
            self = .custom(path: path)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .loginShell:
            try container.encode(Kind.loginShell, forKey: .type)
        case .custom(let path):
            try container.encode(Kind.custom, forKey: .type)
            try container.encode(path, forKey: .path)
        }
    }
}

public enum NewSessionWorkingDirectoryPolicy: Codable, Equatable, Hashable, Sendable {
    case home
    case custom(URL)
    case activePane

    private enum CodingKeys: String, CodingKey {
        case type
        case directory
    }

    private enum Kind: String, Codable {
        case home
        case custom
        case activePane
    }

    /// Decode the persisted schema and record recognized keys so channel recovery can reject newer fields.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decoder.recordKnownKeys(container.allKeys)
        switch (try? container.decode(Kind.self, forKey: .type)) ?? .home {
        case .home:
            self = .home
        case .activePane:
            self = .activePane
        case .custom:
            guard let directory = try? container.decode(URL.self, forKey: .directory) else {
                self = .home
                return
            }
            self = .custom(directory.standardizedFileURL)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .home:
            try container.encode(Kind.home, forKey: .type)
        case .activePane:
            try container.encode(Kind.activePane, forKey: .type)
        case .custom(let directory):
            try container.encode(Kind.custom, forKey: .type)
            try container.encode(directory.standardizedFileURL, forKey: .directory)
        }
    }
}

public struct TerminalPreferences: Codable, Equatable, Hashable, Sendable {
    /// GeistMono Nerd Font Mono, bundled with the app: it matches the interface's Geist Mono and
    /// carries the Nerd Font glyphs that Powerline and icon prompts draw, at one cell wide each.
    public static let defaultFontPostScriptName = "GeistMonoNFM"

    /// The defaults these settings had before new installs got different ones. A saved file that
    /// is missing one of these keys predates it, and its owner was running with the old value, so
    /// decoding keeps that value instead of switching an upgrade to the new default.
    static let legacy = (
        browserDataScope: BrowserDataScope.workspace,
        allowsLocalFileJavaScript: false,
        fontPostScriptName: "Menlo-Regular",
        cursorShape: TerminalCursorShape.block
    )
    public static let defaultFontSize = 12.0
    public static let defaultScrollbackLines = 10_000
    public static let defaultTextFileOpenCommand = "ide browse {file}"
    public static let defaultNativeTextFilePatterns = [
        "*.md", "*.markdown", "*.mdown", "*.mdx", "*.mkd", "*.mkdn",
        "*.json", "*.jsonc", "*.json5", "*.geojson",
        "*.yaml", "*.yml", "*.toml", "*.xml", "*.ini", "*.cfg", "*.conf",
        "*.txt", "*.text", "*.log", "*.csv", "*.tsv",
        "*.html", "*.htm", "*.css", "*.scss", "*.sass", "*.less", "*.js", "*.jsx", "*.ts", "*.tsx", "*.mjs", "*.cjs",
        "*.swift", "*.c", "*.h", "*.m", "*.mm", "*.cc", "*.cpp", "*.cxx", "*.hpp", "*.cs", "*.java", "*.kt", "*.kts", "*.go", "*.rs", "*.py", "*.rb", "*.php", "*.sh", "*.zsh", "*.fish", "*.ps1", "*.psm1", "*.psd1", "*.ps1xml", "*.cdxml", "*.sql",
        "README", "README.md", "LICENSE", "Dockerfile", "Makefile",
        ".env", ".gitignore", ".gitattributes", ".gitmodules", ".editorconfig", ".dockerignore", ".npmrc", ".nvmrc", ".ruby-version", ".tool-versions",
    ]
    public static let defaultBrowserFilePatterns = ["*.html", "*.htm"]
    public static let fontSizeRange = 6.0...72.0
    public static let scrollbackLinesRange = 100...100_000

    public var browserDataScope: BrowserDataScope
    public var webLinkDestination: WebLinkDestination
    public var webLinkRules: [WebLinkRule]
    public var textFileOpenCommand: String
    public var nativeTextFilePatterns: [String]
    public var browserFilePatterns: [String]
    public var allowsLocalFileJavaScript: Bool
    /// Whether a paired companion may read and write this profile's browser cookies. Off means the
    /// companion still keeps its own persistent jar for the profile; nothing crosses the link.
    public var sharesBrowserSignInsWithCompanion: Bool
    public var fontPostScriptName: String
    public var fontSize: Double
    public var terminalAppearance: TerminalAppearance
    public var terminalTheme: TerminalTheme
    public var shell: TerminalShell
    public var newSessionWorkingDirectory: NewSessionWorkingDirectoryPolicy
    public var restoresAgentSessions: Bool
    public var namesTabsFromAgentSessions: Bool
    public var showsIdleAgentIcon: Bool
    /// Whether a workspace running Claude Code as an account other than `~/.claude`'s says which.
    public var showsClaudeAccount: Bool
    /// Whether the usual `~/.claude` sign-in gets a badge too. Off, only another account stands out.
    public var showsDefaultClaudeAccount: Bool
    /// What the badge calls an account. Two sign-ins in one organization only differ by profile.
    public var claudeAccountLabel: ClaudeAccountLabel
    /// Whether the toolbar carries the bell that lists the tabs whose agent needs the user. The
    /// list is kept either way; this only decides whether the toolbar shows it. Global: the
    /// toolbar is the app's, not a workspace's, so no override carries it.
    public var showsAgentNotificationBell: Bool
    /// Whether another program may open a terminal tab, and run a command in it, through a
    /// `myterm://new-tab` link. Global: the link names its own workspace, so no override applies.
    public var acceptsNewTabLinks: Bool
    public var workingIndicatorIcon: WorkingIndicatorIcon
    public var workingIndicatorColor: WorkspaceColor
    public var finishedIndicatorIcon: FinishedIndicatorIcon
    public var finishedIndicatorColor: WorkspaceColor
    public var questionIndicatorIcon: QuestionIndicatorIcon
    public var questionIndicatorColor: WorkspaceColor
    public var scrollbackLines: Int
    public var cursorShape: TerminalCursorShape
    public var cursorBlink: Bool
    public var optionAsMeta: Bool
    public var lineEditingMode: TerminalLineEditingMode
    /// Draws terminals with Metal instead of CoreGraphics. Global: it picks how this Mac draws,
    /// so no workspace override carries it.
    public var gpuRendering: Bool
    /// Whether the ways to start a new conversation are offered. Existing conversation panes work
    /// either way. Global: it turns on a part of the server, which every workspace shares.
    public var usesConversations: Bool
    public var defaultConversationAgent: ConversationAgent
    public var newWorkspaceContent: NewPaneContent
    public var newPaneContent: NewPaneContent
    /// Run by the server before a conversation's first message; empty for none. Global: one server
    /// runs one script.
    public var conversationSetupScript: String
    /// Starting choices for new conversations, by agent and then `ConversationDefaultField`.
    public var conversationDefaults: [String: [String: String]]
    /// Global only: it lets any device that reaches this Mac's server run an agent unsandboxed.
    public var allowsFullConversationAccess: Bool
    /// Whether full access also answers for the person's own hooks and rules. Global, as above.
    public var approvesAllInFullAccess: Bool
    public var conversationWorktree: ConversationWorktreeDefault
    /// Whether `/` finds skills in an agent that spells them otherwise. Global: one composer habit.
    public var unifiesSkillTrigger: Bool
    /// Keeps a conversation to a column that is comfortable to read. Global: it is about this screen.
    public var usesConversationReadingWidth: Bool

    public init(
        browserDataScope: BrowserDataScope = .appWide,
        webLinkDestination: WebLinkDestination = .myterm,
        webLinkRules: [WebLinkRule] = [],
        textFileOpenCommand: String = TerminalPreferences.defaultTextFileOpenCommand,
        nativeTextFilePatterns: [String] = TerminalPreferences.defaultNativeTextFilePatterns,
        browserFilePatterns: [String] = TerminalPreferences.defaultBrowserFilePatterns,
        allowsLocalFileJavaScript: Bool = true,
        sharesBrowserSignInsWithCompanion: Bool = true,
        fontPostScriptName: String = TerminalPreferences.defaultFontPostScriptName,
        fontSize: Double = TerminalPreferences.defaultFontSize,
        terminalAppearance: TerminalAppearance = .system,
        terminalTheme: TerminalTheme = .system,
        shell: TerminalShell = .loginShell,
        newSessionWorkingDirectory: NewSessionWorkingDirectoryPolicy = .home,
        restoresAgentSessions: Bool = true,
        namesTabsFromAgentSessions: Bool = true,
        showsIdleAgentIcon: Bool = false,
        showsClaudeAccount: Bool = true,
        showsDefaultClaudeAccount: Bool = false,
        claudeAccountLabel: ClaudeAccountLabel = .organization,
        showsAgentNotificationBell: Bool = true,
        acceptsNewTabLinks: Bool = false,
        workingIndicatorIcon: WorkingIndicatorIcon = .stirringCook,
        workingIndicatorColor: WorkspaceColor = .gray,
        finishedIndicatorIcon: FinishedIndicatorIcon = .tickDraw,
        finishedIndicatorColor: WorkspaceColor = .blue,
        questionIndicatorIcon: QuestionIndicatorIcon = .pulsingBubble,
        questionIndicatorColor: WorkspaceColor = .purple,
        scrollbackLines: Int = TerminalPreferences.defaultScrollbackLines,
        cursorShape: TerminalCursorShape = .beam,
        cursorBlink: Bool = true,
        optionAsMeta: Bool = true,
        lineEditingMode: TerminalLineEditingMode = .emacs,
        gpuRendering: Bool = false,
        usesConversations: Bool = false,
        defaultConversationAgent: ConversationAgent = .claude,
        newWorkspaceContent: NewPaneContent = .terminal,
        newPaneContent: NewPaneContent = .terminal,
        conversationSetupScript: String = "",
        conversationDefaults: [String: [String: String]] = [:],
        conversationWorktree: ConversationWorktreeDefault = .script,
        allowsFullConversationAccess: Bool = false,
        approvesAllInFullAccess: Bool = false,
        unifiesSkillTrigger: Bool = false,
        usesConversationReadingWidth: Bool = false
    ) {
        self.browserDataScope = browserDataScope
        self.webLinkDestination = webLinkDestination
        self.webLinkRules = webLinkRules
        self.textFileOpenCommand = textFileOpenCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        self.nativeTextFilePatterns = Self.normalizedNativeTextFilePatterns(nativeTextFilePatterns)
        self.browserFilePatterns = Self.normalizedFilePatterns(browserFilePatterns)
        self.allowsLocalFileJavaScript = allowsLocalFileJavaScript
        self.sharesBrowserSignInsWithCompanion = sharesBrowserSignInsWithCompanion
        self.fontPostScriptName = Self.validatedFontName(fontPostScriptName)
        self.fontSize = Self.clampedFontSize(fontSize)
        self.terminalAppearance = terminalAppearance
        self.terminalTheme = terminalTheme
        self.shell = shell
        self.newSessionWorkingDirectory = newSessionWorkingDirectory
        self.restoresAgentSessions = restoresAgentSessions
        self.namesTabsFromAgentSessions = namesTabsFromAgentSessions
        self.showsIdleAgentIcon = showsIdleAgentIcon
        self.showsClaudeAccount = showsClaudeAccount
        self.showsDefaultClaudeAccount = showsDefaultClaudeAccount
        self.claudeAccountLabel = claudeAccountLabel
        self.showsAgentNotificationBell = showsAgentNotificationBell
        self.acceptsNewTabLinks = acceptsNewTabLinks
        self.workingIndicatorIcon = workingIndicatorIcon
        self.workingIndicatorColor = workingIndicatorColor
        self.finishedIndicatorIcon = finishedIndicatorIcon
        self.finishedIndicatorColor = finishedIndicatorColor
        self.questionIndicatorIcon = questionIndicatorIcon
        self.questionIndicatorColor = questionIndicatorColor
        self.scrollbackLines = Self.clampedScrollbackLines(scrollbackLines)
        self.cursorShape = cursorShape
        self.cursorBlink = cursorBlink
        self.optionAsMeta = optionAsMeta
        self.lineEditingMode = lineEditingMode
        self.gpuRendering = gpuRendering
        self.usesConversations = usesConversations
        self.defaultConversationAgent = defaultConversationAgent
        self.newWorkspaceContent = newWorkspaceContent
        self.newPaneContent = newPaneContent
        self.conversationSetupScript = conversationSetupScript.trimmingCharacters(in: .whitespacesAndNewlines)
        self.conversationDefaults = conversationDefaults.filter { !$0.value.isEmpty }
        self.conversationWorktree = conversationWorktree
        self.allowsFullConversationAccess = allowsFullConversationAccess
        self.approvesAllInFullAccess = approvesAllInFullAccess
        self.unifiesSkillTrigger = unifiesSkillTrigger
        self.usesConversationReadingWidth = usesConversationReadingWidth
    }

    public static let `default` = TerminalPreferences()

    public func webLinkDestination(for url: URL) -> WebLinkDestination {
        WebLinkRule.destination(for: url, rules: webLinkRules) ?? webLinkDestination
    }

    public func normalized() -> TerminalPreferences {
        TerminalPreferences(
            browserDataScope: browserDataScope,
            webLinkDestination: webLinkDestination,
            webLinkRules: webLinkRules,
            textFileOpenCommand: textFileOpenCommand,
            nativeTextFilePatterns: nativeTextFilePatterns,
            browserFilePatterns: browserFilePatterns,
            allowsLocalFileJavaScript: allowsLocalFileJavaScript,
            sharesBrowserSignInsWithCompanion: sharesBrowserSignInsWithCompanion,
            fontPostScriptName: fontPostScriptName,
            fontSize: fontSize,
            terminalAppearance: terminalAppearance,
            terminalTheme: terminalTheme,
            shell: shell,
            newSessionWorkingDirectory: newSessionWorkingDirectory,
            restoresAgentSessions: restoresAgentSessions,
            namesTabsFromAgentSessions: namesTabsFromAgentSessions,
            showsIdleAgentIcon: showsIdleAgentIcon,
            showsClaudeAccount: showsClaudeAccount,
            showsDefaultClaudeAccount: showsDefaultClaudeAccount,
            claudeAccountLabel: claudeAccountLabel,
            showsAgentNotificationBell: showsAgentNotificationBell,
            acceptsNewTabLinks: acceptsNewTabLinks,
            workingIndicatorIcon: workingIndicatorIcon,
            workingIndicatorColor: workingIndicatorColor,
            finishedIndicatorIcon: finishedIndicatorIcon,
            finishedIndicatorColor: finishedIndicatorColor,
            questionIndicatorIcon: questionIndicatorIcon,
            questionIndicatorColor: questionIndicatorColor,
            scrollbackLines: scrollbackLines,
            cursorShape: cursorShape,
            cursorBlink: cursorBlink,
            optionAsMeta: optionAsMeta,
            lineEditingMode: lineEditingMode,
            gpuRendering: gpuRendering,
            usesConversations: usesConversations,
            defaultConversationAgent: defaultConversationAgent,
            newWorkspaceContent: newWorkspaceContent,
            newPaneContent: newPaneContent,
            conversationSetupScript: conversationSetupScript,
            conversationDefaults: conversationDefaults,
            conversationWorktree: conversationWorktree,
            allowsFullConversationAccess: allowsFullConversationAccess,
            approvesAllInFullAccess: approvesAllInFullAccess,
            unifiesSkillTrigger: unifiesSkillTrigger,
            usesConversationReadingWidth: usesConversationReadingWidth
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var legacyContainer = encoder.container(keyedBy: LegacyCodingKeys.self)
        try container.encode(browserDataScope, forKey: .browserDataScope)
        try container.encode(webLinkDestination, forKey: .webLinkDestination)
        if !webLinkRules.isEmpty { try container.encode(webLinkRules, forKey: .webLinkRules) }
        try legacyContainer.encode(textFileOpenCommand, forKey: .markdownOpenCommand)
        try container.encode(nativeTextFilePatterns, forKey: .nativeTextFilePatterns)
        try container.encode(browserFilePatterns, forKey: .browserFilePatterns)
        try container.encode(allowsLocalFileJavaScript, forKey: .allowsLocalFileJavaScript)
        try container.encode(sharesBrowserSignInsWithCompanion, forKey: .sharesBrowserSignInsWithCompanion)
        try container.encode(fontPostScriptName, forKey: .fontPostScriptName)
        try container.encode(fontSize, forKey: .fontSize)
        try container.encode(terminalAppearance, forKey: .terminalAppearance)
        try container.encode(terminalTheme, forKey: .terminalTheme)
        try container.encode(shell, forKey: .shell)
        try container.encode(newSessionWorkingDirectory, forKey: .newSessionWorkingDirectory)
        try container.encode(restoresAgentSessions, forKey: .restoresAgentSessions)
        try container.encode(namesTabsFromAgentSessions, forKey: .namesTabsFromAgentSessions)
        try container.encode(showsIdleAgentIcon, forKey: .showsIdleAgentIcon)
        try container.encode(showsClaudeAccount, forKey: .showsClaudeAccount)
        try container.encode(showsDefaultClaudeAccount, forKey: .showsDefaultClaudeAccount)
        try container.encode(claudeAccountLabel, forKey: .claudeAccountLabel)
        try container.encode(showsAgentNotificationBell, forKey: .showsAgentNotificationBell)
        try container.encode(acceptsNewTabLinks, forKey: .acceptsNewTabLinks)
        try container.encode(workingIndicatorIcon, forKey: .workingIndicatorIcon)
        try container.encode(workingIndicatorColor, forKey: .workingIndicatorColor)
        try container.encode(finishedIndicatorIcon, forKey: .finishedIndicatorIcon)
        try container.encode(finishedIndicatorColor, forKey: .finishedIndicatorColor)
        try container.encode(questionIndicatorIcon, forKey: .questionIndicatorIcon)
        try container.encode(questionIndicatorColor, forKey: .questionIndicatorColor)
        try container.encode(scrollbackLines, forKey: .scrollbackLines)
        try container.encode(cursorShape, forKey: .cursorShape)
        try container.encode(cursorBlink, forKey: .cursorBlink)
        try container.encode(optionAsMeta, forKey: .optionAsMeta)
        try container.encode(lineEditingMode, forKey: .lineEditingMode)
        try container.encode(gpuRendering, forKey: .gpuRendering)
        try container.encode(usesConversations, forKey: .usesConversations)
        try container.encode(defaultConversationAgent, forKey: .defaultConversationAgent)
        try container.encode(newWorkspaceContent, forKey: .newWorkspaceContent)
        try container.encode(newPaneContent, forKey: .newPaneContent)
        try container.encode(conversationSetupScript, forKey: .conversationSetupScript)
        try container.encode(conversationDefaults, forKey: .conversationDefaults)
        try container.encode(conversationWorktree, forKey: .conversationWorktree)
        try container.encode(allowsFullConversationAccess, forKey: .allowsFullConversationAccess)
        try container.encode(approvesAllInFullAccess, forKey: .approvesAllInFullAccess)
        try container.encode(unifiesSkillTrigger, forKey: .unifiesSkillTrigger)
        try container.encode(usesConversationReadingWidth, forKey: .usesConversationReadingWidth)
    }

    private enum CodingKeys: String, CodingKey {
        case browserDataScope
        case webLinkDestination
        case webLinkRules
        case textFileOpenCommand
        case nativeTextFilePatterns
        case browserFilePatterns
        case allowsLocalFileJavaScript
        case sharesBrowserSignInsWithCompanion
        case fontPostScriptName
        case fontSize
        case terminalAppearance
        case terminalTheme
        case shell
        case newSessionWorkingDirectory
        case restoresAgentSessions
        case namesTabsFromAgentSessions
        case showsIdleAgentIcon
        case showsClaudeAccount
        case showsDefaultClaudeAccount
        case claudeAccountLabel
        case showsAgentNotificationBell
        case acceptsNewTabLinks
        case workingIndicatorIcon
        case workingIndicatorColor
        case finishedIndicatorIcon
        case finishedIndicatorColor
        case questionIndicatorIcon
        case questionIndicatorColor
        case scrollbackLines
        case cursorShape
        case cursorBlink
        case optionAsMeta
        case lineEditingMode
        case gpuRendering
        case usesConversations
        case defaultConversationAgent
        case newWorkspaceContent
        case newPaneContent
        case conversationSetupScript
        case conversationDefaults
        case allowsFullConversationAccess
        case approvesAllInFullAccess
        case unifiesSkillTrigger
        case usesConversationReadingWidth
        case conversationWorktree
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case markdownOpenCommand
    }

    /// Decode the persisted schema and record recognized keys so channel recovery can reject newer fields.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decoder.recordKnownKeys(container.allKeys)
        let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
        decoder.recordKnownKeys(legacyContainer.allKeys)
        decoder.recordRetiredKeys(try decoder.container(keyedBy: RetiredSettingsCodingKeys.self).allKeys)
        let conversationDefaults = try? container.decode([String: [String: String]].self, forKey: .conversationDefaults)
        decoder.recordOpenDictionary(conversationDefaults, forKey: CodingKeys.conversationDefaults)
        self.init(
            browserDataScope: (try? container.decode(BrowserDataScope.self, forKey: .browserDataScope)) ?? Self.legacy.browserDataScope,
            webLinkDestination: (try? container.decode(WebLinkDestination.self, forKey: .webLinkDestination)) ?? .myterm,
            webLinkRules: (try? container.decode([WebLinkRule].self, forKey: .webLinkRules)) ?? [],
            textFileOpenCommand: (try? container.decode(String.self, forKey: .textFileOpenCommand))
                ?? (try? legacyContainer.decode(String.self, forKey: .markdownOpenCommand))
                ?? Self.defaultTextFileOpenCommand,
            nativeTextFilePatterns: (try? container.decode([String].self, forKey: .nativeTextFilePatterns)) ?? Self.defaultNativeTextFilePatterns,
            browserFilePatterns: (try? container.decode([String].self, forKey: .browserFilePatterns)) ?? Self.defaultBrowserFilePatterns,
            allowsLocalFileJavaScript: (try? container.decode(Bool.self, forKey: .allowsLocalFileJavaScript)) ?? Self.legacy.allowsLocalFileJavaScript,
            sharesBrowserSignInsWithCompanion: (try? container.decode(Bool.self, forKey: .sharesBrowserSignInsWithCompanion)) ?? true,
            fontPostScriptName: (try? container.decode(String.self, forKey: .fontPostScriptName)) ?? Self.legacy.fontPostScriptName,
            fontSize: (try? container.decode(Double.self, forKey: .fontSize)) ?? Self.defaultFontSize,
            terminalAppearance: (try? container.decode(TerminalAppearance.self, forKey: .terminalAppearance)) ?? .system,
            terminalTheme: (try? container.decode(TerminalTheme.self, forKey: .terminalTheme)) ?? .system,
            shell: (try? container.decode(TerminalShell.self, forKey: .shell)) ?? .loginShell,
            newSessionWorkingDirectory: (try? container.decode(NewSessionWorkingDirectoryPolicy.self, forKey: .newSessionWorkingDirectory)) ?? .home,
            restoresAgentSessions: (try? container.decode(Bool.self, forKey: .restoresAgentSessions)) ?? true,
            namesTabsFromAgentSessions: (try? container.decode(Bool.self, forKey: .namesTabsFromAgentSessions)) ?? true,
            showsIdleAgentIcon: (try? container.decode(Bool.self, forKey: .showsIdleAgentIcon)) ?? false,
            showsClaudeAccount: (try? container.decode(Bool.self, forKey: .showsClaudeAccount)) ?? true,
            showsDefaultClaudeAccount: (try? container.decode(Bool.self, forKey: .showsDefaultClaudeAccount)) ?? false,
            claudeAccountLabel: (try? container.decode(ClaudeAccountLabel.self, forKey: .claudeAccountLabel)) ?? .organization,
            showsAgentNotificationBell: (try? container.decode(Bool.self, forKey: .showsAgentNotificationBell)) ?? true,
            acceptsNewTabLinks: (try? container.decode(Bool.self, forKey: .acceptsNewTabLinks)) ?? false,
            workingIndicatorIcon: (try? container.decode(WorkingIndicatorIcon.self, forKey: .workingIndicatorIcon)) ?? .stirringCook,
            workingIndicatorColor: (try? container.decode(WorkspaceColor.self, forKey: .workingIndicatorColor)) ?? .gray,
            finishedIndicatorIcon: (try? container.decode(FinishedIndicatorIcon.self, forKey: .finishedIndicatorIcon)) ?? .tickDraw,
            finishedIndicatorColor: (try? container.decode(WorkspaceColor.self, forKey: .finishedIndicatorColor)) ?? .blue,
            questionIndicatorIcon: (try? container.decode(QuestionIndicatorIcon.self, forKey: .questionIndicatorIcon)) ?? .pulsingBubble,
            questionIndicatorColor: (try? container.decode(WorkspaceColor.self, forKey: .questionIndicatorColor)) ?? .purple,
            scrollbackLines: (try? container.decode(Int.self, forKey: .scrollbackLines)) ?? Self.defaultScrollbackLines,
            cursorShape: (try? container.decode(TerminalCursorShape.self, forKey: .cursorShape)) ?? Self.legacy.cursorShape,
            cursorBlink: (try? container.decode(Bool.self, forKey: .cursorBlink)) ?? true,
            optionAsMeta: (try? container.decode(Bool.self, forKey: .optionAsMeta)) ?? true,
            lineEditingMode: (try? container.decode(TerminalLineEditingMode.self, forKey: .lineEditingMode)) ?? .emacs,
            gpuRendering: (try? container.decode(Bool.self, forKey: .gpuRendering)) ?? false,
            usesConversations: (try? container.decode(Bool.self, forKey: .usesConversations)) ?? false,
            defaultConversationAgent: (try? container.decode(ConversationAgent.self, forKey: .defaultConversationAgent)) ?? .claude,
            newWorkspaceContent: (try? container.decode(NewPaneContent.self, forKey: .newWorkspaceContent)) ?? .terminal,
            newPaneContent: (try? container.decode(NewPaneContent.self, forKey: .newPaneContent)) ?? .terminal,
            conversationSetupScript: (try? container.decode(String.self, forKey: .conversationSetupScript)) ?? "",
            conversationDefaults: conversationDefaults ?? [:],
            conversationWorktree: (try? container.decode(
                ConversationWorktreeDefault.self, forKey: .conversationWorktree)) ?? .script,
            allowsFullConversationAccess: (try? container.decode(
                Bool.self, forKey: .allowsFullConversationAccess)) ?? false,
            approvesAllInFullAccess: (try? container.decode(
                Bool.self, forKey: .approvesAllInFullAccess)) ?? false,
            unifiesSkillTrigger: (try? container.decode(Bool.self, forKey: .unifiesSkillTrigger)) ?? false,
            usesConversationReadingWidth: (try? container.decode(
                Bool.self, forKey: .usesConversationReadingWidth)) ?? false
        )
    }

    private static func validatedFontName(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? defaultFontPostScriptName : trimmed
    }

    private static func clampedFontSize(_ value: Double) -> Double {
        guard value.isFinite else { return defaultFontSize }
        return min(max(value, fontSizeRange.lowerBound), fontSizeRange.upperBound)
    }

    private static func clampedScrollbackLines(_ value: Int) -> Int {
        min(max(value, scrollbackLinesRange.lowerBound), scrollbackLinesRange.upperBound)
    }

    public func matchesNativeTextFile(_ url: URL) -> Bool {
        matches(url, patterns: nativeTextFilePatterns)
    }

    public func matchesBrowserFile(_ url: URL) -> Bool {
        matches(url, patterns: browserFilePatterns)
    }

    private func matches(_ url: URL, patterns: [String]) -> Bool {
        let filename = url.lastPathComponent.lowercased()
        return patterns.contains { pattern in
            let normalized = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty else { return false }
            if normalized.hasPrefix("*.") {
                let suffix = String(normalized.dropFirst())
                return suffix.count > 1 && filename.hasSuffix(suffix)
            }
            return filename == normalized
        }
    }

    private static func normalizedNativeTextFilePatterns(_ patterns: [String]) -> [String] {
        normalizedFilePatterns(patterns)
    }

    private static func normalizedFilePatterns(_ patterns: [String]) -> [String] {
        patterns.compactMap { pattern in
            let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }
}

public struct TerminalPreferencesOverrides: Codable, Equatable, Hashable, Sendable {
    public var browserDataScope: BrowserDataScope?
    public var webLinkDestination: WebLinkDestination?
    public var webLinkRules: [WebLinkRule]?
    public var textFileOpenCommand: String?
    public var nativeTextFilePatterns: [String]?
    public var browserFilePatterns: [String]?
    public var allowsLocalFileJavaScript: Bool?
    public var sharesBrowserSignInsWithCompanion: Bool?
    public var fontPostScriptName: String?
    public var fontSize: Double?
    public var terminalAppearance: TerminalAppearance?
    public var terminalTheme: TerminalTheme?
    public var shell: TerminalShell?
    public var newSessionWorkingDirectory: NewSessionWorkingDirectoryPolicy?
    public var scrollbackLines: Int?
    public var cursorShape: TerminalCursorShape?
    public var cursorBlink: Bool?
    public var optionAsMeta: Bool?
    public var lineEditingMode: TerminalLineEditingMode?
    public var defaultConversationAgent: ConversationAgent?
    public var newWorkspaceContent: NewPaneContent?
    public var newPaneContent: NewPaneContent?
    public var conversationDefaults: [String: [String: String]]?
    public var conversationWorktree: ConversationWorktreeDefault?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case browserDataScope
        case webLinkDestination
        case webLinkRules
        case textFileOpenCommand
        case nativeTextFilePatterns
        case browserFilePatterns
        case allowsLocalFileJavaScript
        case sharesBrowserSignInsWithCompanion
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
        case defaultConversationAgent
        case newWorkspaceContent
        case newPaneContent
        case conversationDefaults
        case conversationWorktree
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case markdownOpenCommand
    }

    /// Decode the persisted schema and record recognized keys so channel recovery can reject newer fields.
    public init(from decoder: Decoder) throws {
        self.init()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacyContainer = try decoder.container(keyedBy: LegacyCodingKeys.self)
        decoder.recordKnownKeys(container.allKeys)
        decoder.recordKnownKeys(legacyContainer.allKeys)
        decoder.recordRetiredKeys(try decoder.container(keyedBy: RetiredSettingsCodingKeys.self).allKeys)
        decoder.recordRetiredKeys(try decoder.container(keyedBy: RetiredOverrideCodingKeys.self).allKeys)
        browserDataScope = try? container.decodeIfPresent(BrowserDataScope.self, forKey: .browserDataScope)
        webLinkDestination = try? container.decodeIfPresent(WebLinkDestination.self, forKey: .webLinkDestination)
        webLinkRules = try? container.decodeIfPresent([WebLinkRule].self, forKey: .webLinkRules)
        textFileOpenCommand = (try? container.decodeIfPresent(String.self, forKey: .textFileOpenCommand))
            ?? (try? legacyContainer.decodeIfPresent(String.self, forKey: .markdownOpenCommand))
        nativeTextFilePatterns = try? container.decodeIfPresent([String].self, forKey: .nativeTextFilePatterns)
        browserFilePatterns = try? container.decodeIfPresent([String].self, forKey: .browserFilePatterns)
        allowsLocalFileJavaScript = try? container.decodeIfPresent(Bool.self, forKey: .allowsLocalFileJavaScript)
        sharesBrowserSignInsWithCompanion = try? container.decodeIfPresent(Bool.self, forKey: .sharesBrowserSignInsWithCompanion)
        fontPostScriptName = try? container.decodeIfPresent(String.self, forKey: .fontPostScriptName)
        fontSize = try? container.decodeIfPresent(Double.self, forKey: .fontSize)
        terminalAppearance = try? container.decodeIfPresent(TerminalAppearance.self, forKey: .terminalAppearance)
        terminalTheme = try? container.decodeIfPresent(TerminalTheme.self, forKey: .terminalTheme)
        shell = try? container.decodeIfPresent(TerminalShell.self, forKey: .shell)
        newSessionWorkingDirectory = try? container.decodeIfPresent(NewSessionWorkingDirectoryPolicy.self, forKey: .newSessionWorkingDirectory)
        scrollbackLines = try? container.decodeIfPresent(Int.self, forKey: .scrollbackLines)
        cursorShape = try? container.decodeIfPresent(TerminalCursorShape.self, forKey: .cursorShape)
        cursorBlink = try? container.decodeIfPresent(Bool.self, forKey: .cursorBlink)
        optionAsMeta = try? container.decodeIfPresent(Bool.self, forKey: .optionAsMeta)
        lineEditingMode = try? container.decodeIfPresent(TerminalLineEditingMode.self, forKey: .lineEditingMode)
        defaultConversationAgent = try? container.decodeIfPresent(ConversationAgent.self, forKey: .defaultConversationAgent)
        newWorkspaceContent = try? container.decodeIfPresent(NewPaneContent.self, forKey: .newWorkspaceContent)
        newPaneContent = try? container.decodeIfPresent(NewPaneContent.self, forKey: .newPaneContent)
        conversationDefaults = try? container.decodeIfPresent(
            [String: [String: String]].self, forKey: .conversationDefaults)
        decoder.recordOpenDictionary(conversationDefaults, forKey: CodingKeys.conversationDefaults)
        conversationWorktree = try? container.decodeIfPresent(
            ConversationWorktreeDefault.self, forKey: .conversationWorktree)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        var legacyContainer = encoder.container(keyedBy: LegacyCodingKeys.self)
        try container.encodeIfPresent(browserDataScope, forKey: .browserDataScope)
        try container.encodeIfPresent(webLinkDestination, forKey: .webLinkDestination)
        try container.encodeIfPresent(webLinkRules, forKey: .webLinkRules)
        try legacyContainer.encodeIfPresent(textFileOpenCommand, forKey: .markdownOpenCommand)
        try container.encodeIfPresent(nativeTextFilePatterns, forKey: .nativeTextFilePatterns)
        try container.encodeIfPresent(browserFilePatterns, forKey: .browserFilePatterns)
        try container.encodeIfPresent(allowsLocalFileJavaScript, forKey: .allowsLocalFileJavaScript)
        try container.encodeIfPresent(sharesBrowserSignInsWithCompanion, forKey: .sharesBrowserSignInsWithCompanion)
        try container.encodeIfPresent(fontPostScriptName, forKey: .fontPostScriptName)
        try container.encodeIfPresent(fontSize, forKey: .fontSize)
        try container.encodeIfPresent(terminalAppearance, forKey: .terminalAppearance)
        try container.encodeIfPresent(terminalTheme, forKey: .terminalTheme)
        try container.encodeIfPresent(shell, forKey: .shell)
        try container.encodeIfPresent(newSessionWorkingDirectory, forKey: .newSessionWorkingDirectory)
        try container.encodeIfPresent(scrollbackLines, forKey: .scrollbackLines)
        try container.encodeIfPresent(cursorShape, forKey: .cursorShape)
        try container.encodeIfPresent(cursorBlink, forKey: .cursorBlink)
        try container.encodeIfPresent(optionAsMeta, forKey: .optionAsMeta)
        try container.encodeIfPresent(lineEditingMode, forKey: .lineEditingMode)
        try container.encodeIfPresent(defaultConversationAgent, forKey: .defaultConversationAgent)
        try container.encodeIfPresent(newWorkspaceContent, forKey: .newWorkspaceContent)
        try container.encodeIfPresent(newPaneContent, forKey: .newPaneContent)
        try container.encodeIfPresent(conversationDefaults, forKey: .conversationDefaults)
        try container.encodeIfPresent(conversationWorktree, forKey: .conversationWorktree)
    }

    public func applying(to base: TerminalPreferences) -> TerminalPreferences {
        TerminalPreferences(
            browserDataScope: browserDataScope ?? base.browserDataScope,
            webLinkDestination: webLinkDestination ?? base.webLinkDestination,
            webLinkRules: webLinkRules ?? base.webLinkRules,
            textFileOpenCommand: textFileOpenCommand ?? base.textFileOpenCommand,
            nativeTextFilePatterns: nativeTextFilePatterns ?? base.nativeTextFilePatterns,
            browserFilePatterns: browserFilePatterns ?? base.browserFilePatterns,
            allowsLocalFileJavaScript: allowsLocalFileJavaScript ?? base.allowsLocalFileJavaScript,
            sharesBrowserSignInsWithCompanion: sharesBrowserSignInsWithCompanion ?? base.sharesBrowserSignInsWithCompanion,
            fontPostScriptName: fontPostScriptName ?? base.fontPostScriptName,
            fontSize: fontSize ?? base.fontSize,
            terminalAppearance: terminalAppearance ?? base.terminalAppearance,
            terminalTheme: terminalTheme ?? base.terminalTheme,
            shell: shell ?? base.shell,
            newSessionWorkingDirectory: newSessionWorkingDirectory ?? base.newSessionWorkingDirectory,
            // Terminal agent settings are global only: how an agent in a shell behaves is the same in
            // every workspace. Which agent a new conversation uses is the one choice that is not.
            restoresAgentSessions: base.restoresAgentSessions,
            namesTabsFromAgentSessions: base.namesTabsFromAgentSessions,
            showsIdleAgentIcon: base.showsIdleAgentIcon,
            showsClaudeAccount: base.showsClaudeAccount,
            showsDefaultClaudeAccount: base.showsDefaultClaudeAccount,
            claudeAccountLabel: base.claudeAccountLabel,
            // Global only: the toolbar is the app's, so an override has nothing to say about it.
            showsAgentNotificationBell: base.showsAgentNotificationBell,
            // Global only: a link that names its workspace cannot be governed by that workspace.
            acceptsNewTabLinks: base.acceptsNewTabLinks,
            workingIndicatorIcon: base.workingIndicatorIcon,
            workingIndicatorColor: base.workingIndicatorColor,
            finishedIndicatorIcon: base.finishedIndicatorIcon,
            finishedIndicatorColor: base.finishedIndicatorColor,
            questionIndicatorIcon: base.questionIndicatorIcon,
            questionIndicatorColor: base.questionIndicatorColor,
            scrollbackLines: scrollbackLines ?? base.scrollbackLines,
            cursorShape: cursorShape ?? base.cursorShape,
            cursorBlink: cursorBlink ?? base.cursorBlink,
            optionAsMeta: optionAsMeta ?? base.optionAsMeta,
            lineEditingMode: lineEditingMode ?? base.lineEditingMode,
            // Global only: how this Mac draws is not something a workspace can have an opinion on.
            gpuRendering: base.gpuRendering,
            usesConversations: base.usesConversations,
            defaultConversationAgent: defaultConversationAgent ?? base.defaultConversationAgent,
            newWorkspaceContent: newWorkspaceContent ?? base.newWorkspaceContent,
            newPaneContent: newPaneContent ?? base.newPaneContent,
            conversationSetupScript: base.conversationSetupScript,
            // Field by field, so overriding one agent's model leaves the rest inherited.
            conversationDefaults: base.conversationDefaults.merging(conversationDefaults ?? [:]) {
                $0.merging($1) { _, override in override }
            }.mapValues { $0.filter { !$0.value.isEmpty } },
            conversationWorktree: conversationWorktree ?? base.conversationWorktree,
            allowsFullConversationAccess: base.allowsFullConversationAccess,
            approvesAllInFullAccess: base.approvesAllInFullAccess,
            unifiesSkillTrigger: base.unifiesSkillTrigger,
            usesConversationReadingWidth: base.usesConversationReadingWidth
        )
    }
}
