import MyTermCore
import MyTermUI
import SwiftUI

enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "General", terminal = "Terminal", browser = "Browser"
    case agents = "Agents", conversations = "Conversations", companion = "Companion", permissions = "Permissions"

    var id: Self { self }
    var index: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    var isScoped: Bool {
        switch self {
        case .general, .terminal, .browser, .conversations: true
        case .agents, .companion, .permissions: false
        }
    }

    /// The sidebar groups, separated by a gap the way System Settings groups its panes.
    static let sidebarGroups: [[SettingsSection]] = [
        [.general],
        [.terminal, .browser],
        [.agents, .conversations, .companion],
        [.permissions],
    ]

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .terminal: "terminal.fill"
        case .browser: "globe"
        case .agents: "sparkles"
        case .conversations: "bubble.left.and.bubble.right.fill"
        case .companion: "iphone"
        case .permissions: "hand.raised.fill"
        }
    }

    var tint: Color {
        switch self {
        case .general: Color(red: 0.55, green: 0.56, blue: 0.60)
        case .terminal: Color(red: 0.20, green: 0.21, blue: 0.24)
        case .browser: Color(red: 0.16, green: 0.48, blue: 0.98)
        case .agents: Color(red: 0.62, green: 0.36, blue: 0.95)
        case .conversations: Color(red: 0.95, green: 0.55, blue: 0.20)
        case .companion: Color(red: 0.20, green: 0.74, blue: 0.40)
        case .permissions: Color(red: 0.13, green: 0.55, blue: 0.96)
        }
    }
}

/// One setting that search can find. `card` is the title of the `SettingsCard` that holds it, so
/// a result can scroll to that card. It is nil when the card only shows in some states.
struct SettingsSearchEntry: Identifiable, Hashable {
    let section: SettingsSection
    let card: String?
    let title: String
    var keywords: [String] = []
    /// The setting shows only in Global settings, so a result for it switches the scope to Global.
    var isGlobalOnly = false

    var id: String { "\(section.rawValue)/\(card ?? "")/\(title)" }

    fileprivate var searchText: String {
        ([title, card ?? ""] + keywords).joined(separator: " ")
    }
}

enum SettingsSearch {
    struct SectionResult: Identifiable, Equatable {
        let section: SettingsSection
        let entries: [SettingsSearchEntry]
        var id: SettingsSection { section }
    }

    /// Sections whose name or settings match every word of `query`, in sidebar order. A section
    /// that matches only by name has no entries.
    static func results(for query: String, in entries: [SettingsSearchEntry] = index) -> [SectionResult] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return [] }

        func matches(_ text: String) -> Bool {
            terms.allSatisfy { text.localizedStandardContains($0) }
        }

        return SettingsSection.allCases.compactMap { section in
            let matching = entries.enumerated()
                .filter { $0.element.section == section && matches($0.element.searchText) }
                .sorted { lhs, rhs in
                    let left = rank(lhs.element, terms: terms), right = rank(rhs.element, terms: terms)
                    return left == right ? lhs.offset < rhs.offset : left < right
                }
                .map(\.element)
            guard !matching.isEmpty || matches(section.rawValue) else { return nil }
            return SectionResult(section: section, entries: matching)
        }
    }

    private static func rank(_ entry: SettingsSearchEntry, terms: [String]) -> Int {
        let title = entry.title.lowercased()
        if let first = terms.first?.lowercased(), title.hasPrefix(first) { return 0 }
        if terms.allSatisfy({ entry.title.localizedStandardContains($0) }) { return 1 }
        return 2
    }

    static let index: [SettingsSearchEntry] = staticIndex + permissionEntries

    private static let permissionEntries: [SettingsSearchEntry] = SystemPermission.Group.allCases.flatMap { group in
        group.permissions.map { permission in
            SettingsSearchEntry(section: .permissions, card: group.title, title: permission.title,
                                keywords: [permission.detail, "privacy", "access"])
        }
    }

    private static let staticIndex: [SettingsSearchEntry] = [
        .init(section: .general, card: "Default terminal", title: "Make MyTerm the default terminal",
              keywords: ["scripts", "executable", "ssh", "open with"], isGlobalOnly: true),
        .init(section: .general, card: "Closed tabs", title: "Reopen closed tabs",
              keywords: ["undo", "close", "restore", "workspace", "shift command t"], isGlobalOnly: true),
        .init(section: .general, card: "Links from other apps", title: "Allow new-tab links",
              keywords: ["url", "token", "scripts", "websites", "deep link"], isGlobalOnly: true),
        .init(section: .general, card: "Workspaces", title: "Show workspace numbers while ⌘ is held",
              keywords: ["shortcut", "command", "number keys", "sidebar"], isGlobalOnly: true),
        .init(section: .general, card: "Server", title: "Start the MyTerm server at login",
              keywords: ["boot", "restart", "launch", "phone"], isGlobalOnly: true),
        .init(section: .general, card: "Updates", title: "Release channel", keywords: ["beta", "stable"], isGlobalOnly: true),
        .init(section: .general, card: "Updates", title: "Check for updates automatically",
              keywords: ["upgrade", "version"], isGlobalOnly: true),
        .init(section: .general, card: "Updates", title: "Installed version", keywords: ["build", "about"], isGlobalOnly: true),
        .init(section: .general, card: "Updates", title: "Check for updates now", keywords: ["upgrade"], isGlobalOnly: true),
        .init(section: .general, card: "Workspaces", title: "New workspace opens with",
              keywords: ["terminal", "browser", "conversation"]),
        .init(section: .general, card: "Workspaces", title: "New pane opens with",
              keywords: ["terminal", "browser", "conversation", "split"]),

        .init(section: .terminal, card: "Text and color", title: "Font", keywords: ["typeface", "nerd font", "powerline"]),
        .init(section: .terminal, card: "Text and color", title: "Font size", keywords: ["points", "zoom", "text size"]),
        .init(section: .terminal, card: "Text and color", title: "Appearance", keywords: ["dark", "light", "mode"]),
        .init(section: .terminal, card: "Text and color", title: "Color theme",
              keywords: ["colour", "solarized", "palette"]),
        .init(section: .terminal, card: "New sessions", title: "Shell", keywords: ["zsh", "bash", "fish", "login"]),
        .init(section: .terminal, card: "New sessions", title: "Working directory",
              keywords: ["folder", "home", "cwd", "start"]),
        .init(section: .terminal, card: "Behavior", title: "GPU rendering (experimental)",
              keywords: ["metal", "graphics", "performance"], isGlobalOnly: true),
        .init(section: .terminal, card: "Behavior", title: "Scrollback lines", keywords: ["history", "buffer"]),
        .init(section: .terminal, card: "Behavior", title: "Cursor shape", keywords: ["block", "beam", "underline", "caret"]),
        .init(section: .terminal, card: "Behavior", title: "Blink cursor", keywords: ["caret"]),
        .init(section: .terminal, card: "Behavior", title: "Use Option as Meta", keywords: ["alt", "keyboard", "emacs"]),
        .init(section: .terminal, card: "Behavior", title: "Shell line editing", keywords: ["vi", "emacs", "keyboard"]),

        .init(section: .browser, card: "Sign-ins and cookies", title: "Browser data",
              keywords: ["cookies", "profile", "sign-in", "login"]),
        .init(section: .browser, card: "Links from terminals", title: "Open web links in",
              keywords: ["default browser", "safari", "chrome", "url"]),
        .init(section: .browser, card: "Links from terminals", title: "Browser rules",
              keywords: ["domain", "path", "default browser", "url"]),
        .init(section: .browser, card: "File links", title: "Browser file patterns", keywords: ["html", "pdf", "glob"]),
        .init(section: .browser, card: "File links", title: "Run JavaScript in local pages", keywords: ["script", "html"]),
        .init(section: .browser, card: "File links", title: "Open text files with",
              keywords: ["editor", "code", "command"]),
        .init(section: .browser, card: "File links", title: "Text file patterns", keywords: ["json", "editor", "glob"]),
        .init(section: .browser, card: "Passkeys · whole app", title: "Passkeys",
              keywords: ["webauthn", "credential", "password"]),

        .init(section: .agents, card: "Activity hooks", title: "Claude Code hooks", keywords: ["agent", "install"]),
        .init(section: .agents, card: "Activity hooks", title: "Codex hooks", keywords: ["agent", "install", "openai"]),
        .init(section: .agents, card: "Activity hooks", title: "Antigravity hooks", keywords: ["agent", "install", "gemini"]),
        .init(section: .agents, card: "Activity hooks", title: "Grok hooks", keywords: ["agent", "install"]),
        .init(section: .agents, card: "When an agent needs you", title: "Notify when an agent needs you",
              keywords: ["notifications", "banner", "alert"]),
        .init(section: .agents, card: "When an agent needs you", title: "Name the notification after",
              keywords: ["notifications"]),
        .init(section: .agents, card: "When an agent needs you", title: "Show the agent bell in the toolbar",
              keywords: ["notifications", "inbox"]),
        .init(section: .agents, card: "When an agent needs you", title: "Group the session inbox by status",
              keywords: ["inbox", "working", "done", "sections"]),
        .init(section: .agents, card: "When an agent needs you", title: "Show the inbox in the sidebar",
              keywords: ["inbox", "sidebar", "workspaces"]),
        .init(section: .agents, card: "When an agent needs you", title: "Show what working agents are doing",
              keywords: ["inbox", "status", "progress", "osc 7501", "claude"]),
        .init(section: .agents, card: "Indicators", title: "Working indicator", keywords: ["icon", "color", "cook", "status"]),
        .init(section: .agents, card: "Indicators", title: "Finished indicator", keywords: ["icon", "color", "done", "status"]),
        .init(section: .agents, card: "Indicators", title: "Question indicator", keywords: ["icon", "color", "waiting", "status"]),
        .init(section: .agents, card: "Sessions", title: "Restore agent sessions", keywords: ["resume", "relaunch"]),
        .init(section: .agents, card: "Sessions", title: "Name tabs after agent sessions", keywords: ["title", "tab name"]),
        .init(section: .agents, card: "Sessions", title: "Show the agent's icon when it's idle", keywords: ["sidebar"]),
        .init(section: .agents, card: "Sessions", title: "Show which Claude account is in use",
              keywords: ["CLAUDE_CONFIG_DIR", "profile", "organization"]),
        .init(section: .agents, card: "Sessions", title: "Show the default account too", keywords: ["claude"]),
        .init(section: .agents, card: "Sessions", title: "Name the account by", keywords: ["claude", "organization", "profile"]),

        .init(section: .conversations, card: "Conversations", title: "Use conversations (beta)",
              keywords: ["chat", "claude", "codex", "grok", "agent"], isGlobalOnly: true),
        .init(section: .conversations, card: "Conversations", title: "Allow full access",
              keywords: ["sandbox", "codex", "permissions", "danger"], isGlobalOnly: true),
        .init(section: .conversations, card: "Conversations", title: "Use / for skills in every agent (beta)",
              keywords: ["slash", "dollar", "codex", "skill", "command"], isGlobalOnly: true),
        .init(section: .conversations, card: "Conversations", title: "Keep conversations to a reading width",
              keywords: ["column", "wide", "narrow"], isGlobalOnly: true),
        .init(section: .conversations, card: nil, title: "Agent for new conversations",
              keywords: ["claude", "codex", "grok", "default"]),
        .init(section: .conversations, card: nil, title: "Profile", keywords: ["conversation", "claude", "account"]),
        .init(section: .conversations, card: nil, title: "Model",
              keywords: ["conversation", "default", "claude defaults", "codex defaults", "grok defaults"]),
        .init(section: .conversations, card: nil, title: "Reasoning", keywords: ["conversation", "effort", "thinking"]),
        .init(section: .conversations, card: nil, title: "Permissions",
              keywords: ["conversation", "ask", "plan", "skip"]),
        .init(section: .conversations, card: nil, title: "Start in a new worktree",
              keywords: ["conversation", "git", "worktree"]),
        .init(section: .conversations, card: nil, title: "Session setup script",
              keywords: ["conversation", "worktree", "script"], isGlobalOnly: true),

        .init(section: .companion, card: nil, title: "Relay", keywords: ["server", "setup link", "connect"]),
        .init(section: .companion, card: nil, title: "Add a device", keywords: ["iphone", "ipad", "phone", "code", "approve"]),
        .init(section: .companion, card: nil, title: "Account devices", keywords: ["revoke", "remove", "phone"]),
        .init(section: .companion, card: nil, title: "Take control automatically",
              keywords: ["typing", "control", "iphone", "ipad", "take over", "resize"]),
        .init(section: .companion, card: nil, title: "Record this Mac's connection",
              keywords: ["diagnostics", "log", "debug"]),
        .init(section: .companion, card: nil, title: "Deployment credentials",
              keywords: ["unattended", "server", "account anchor", "export", "revoke", "secret"]),
    ]
}

/// The pages visited in the Settings window, for the toolbar's back and forward buttons.
struct SettingsHistory: Equatable {
    private(set) var pages: [SettingsSection]
    private(set) var position = 0

    init(_ start: SettingsSection) { pages = [start] }

    var current: SettingsSection { pages[position] }
    var canGoBack: Bool { position > 0 }
    var canGoForward: Bool { position < pages.count - 1 }

    mutating func visit(_ section: SettingsSection) {
        guard section != current else { return }
        pages.removeSubrange((position + 1)...)
        pages.append(section)
        position += 1
    }

    mutating func goBack() {
        if canGoBack { position -= 1 }
    }

    mutating func goForward() {
        if canGoForward { position += 1 }
    }
}

/// A row in the Settings sidebar: a page, or one search result on a page.
enum SettingsSidebarItem: Hashable {
    case section(SettingsSection)
    case result(SettingsSearchEntry.ID)
}

/// The colored rounded tile that System Settings puts beside each pane.
struct SettingsSectionIcon: View {
    let section: SettingsSection
    var size: CGFloat = 22

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(section.tint.gradient)
            .overlay {
                RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                    .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
            }
            .overlay {
                Image(systemName: section.symbol)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct SettingsHighlightedCardKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// The card a search result just scrolled to. The card outlines itself for a moment.
    var settingsHighlightedCard: String? {
        get { self[SettingsHighlightedCardKey.self] }
        set { self[SettingsHighlightedCardKey.self] = newValue }
    }
}

/// A separator between rows of a settings card, inset like the rows of a grouped form.
struct SettingsRowDivider: View {
    var body: some View {
        Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, SettingsCard.rowInset)
    }
}

/// Puts the switch at the trailing edge of its row, the way System Settings lays out a toggle.
struct SettingsSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 16) {
            // The switch below carries the label for VoiceOver.
            configuration.label.accessibilityHidden(true)
            Spacer(minLength: 8)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
                .labelsHidden()
        }
    }
}

/// Puts the label on the leading edge of its row and the value or control on the trailing edge.
struct SettingsLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 16) {
            configuration.label
            Spacer(minLength: 8)
            configuration.content
        }
    }
}

/// The search field at the top of the sidebar: one rounded fill, like the field in System Settings.
/// `.searchable` is not used here because, in a sidebar, macOS draws its own container around the
/// field's bezel, which shows two outlines.
struct SettingsSearchField: View {
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(true)
            TextField("Search Settings", text: $text, prompt: Text("Search Settings"))
                .textFieldStyle(.plain)
                .labelsHidden()
                .focused(isFocused)
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary)
                .help("Clear search")
                .accessibilityLabel("Clear search")
            }
        }
        .font(Theme.Font.ui(13))
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(isFocused.wrappedValue ? Theme.accent.opacity(0.7) : .clear, lineWidth: 1.5)
        }
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onTapGesture { isFocused.wrappedValue = true }
    }
}
