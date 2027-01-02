import AppKit
import CoreText
import Foundation
import MyTermCore
import MyTermPlatform
import MyTermBrowserSync
import MyTermUI
import SwiftUI

/// The settings window, opened by the Global, Folder and Workspace Settings commands.
enum SettingsWindow {
    static let id = "settings"
}

struct SettingsView: View {
    @Bindable var model: AppModel

    @State private var passkeyAccess = PasskeyAccessController()
    @State private var defaultTerminal = DefaultTerminalController()
    @State private var claudeHooks = AgentHooksController(target: .claude)
    @State private var codexHooks = AgentHooksController(target: .codex)
    @State private var antigravityHooks = AgentHooksController(target: .antigravity)
    @State private var grokHooks = AgentHooksController(target: .grok)
    @State private var installedBrowsers = ExternalBrowserCatalog.installedBrowsers()
    @State private var confirmsObsoleteBrowserDenials = false
    @AppStorage(SessionInboxSection.settingKey) private var groupsInboxByStatus = false
    @AppStorage(ProgramStatusReport.settingKey) private var readsProgramStatus = false
    @AppStorage(SessionInboxSection.sidebarSettingKey) private var showsInboxInSidebar = false
    @AppStorage(CommandKeyObserver.showsWorkspaceNumbersKey) private var showsWorkspaceNumbers = false
    @AppStorage(AppModel.reopenClosedItemsSettingKey) private var reopensClosedItems = false

    @State private var history = SettingsHistory(.general)
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool
    @State private var selectedResultID: SettingsSearchEntry.ID?
    @State private var scrollRequest: ScrollRequest?
    @State private var highlightedCard: String?
    @State private var scopeWorkspaceID: WorkspaceID?
    @State private var scopeFolderID: WorkspaceFolderID?
    @State private var showingProductionRelayRequirement = false

    private var section: SettingsSection { history.current }

    /// Asks the detail column to scroll to a card, or to the top when `card` is nil. The token
    /// makes a second request for the same card scroll again.
    private struct ScrollRequest: Equatable {
        let card: String?
        let token = UUID()
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detail
        }
        .onChange(of: searchText) { _, _ in selectedResultID = nil }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                ControlGroup {
                    Button { navigateInHistory { $0.goBack() } } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                    .disabled(!history.canGoBack)
                    .keyboardShortcut("[", modifiers: .command)
                    .help("Back")

                    Button { navigateInHistory { $0.goForward() } } label: {
                        Label("Forward", systemImage: "chevron.right")
                    }
                    .disabled(!history.canGoForward)
                    .keyboardShortcut("]", modifiers: .command)
                    .help("Forward")
                }
                .controlGroupStyle(.navigation)
            }
        }
        .background { sectionShortcuts }
        .font(Theme.Font.ui(13, weight: .medium))
        .foregroundStyle(Theme.textPrimary)
        .tint(Theme.accent)
        .toggleStyle(.switch)
        .labeledContentStyle(SettingsLabeledContentStyle())
        .pickerStyle(.menu)
        .frame(minWidth: 820, idealWidth: 920, maxWidth: .infinity,
               minHeight: 560, idealHeight: 720, maxHeight: .infinity)
        .onAppear { repairScope() }
        .onChange(of: model.folders.map(\.id)) { _, _ in repairScope() }
        .onChange(of: model.workspaces.map(\.id)) { _, _ in repairScope() }
    }

    // MARK: Sidebar

    private var searchResults: [SettingsSearch.SectionResult] {
        SettingsSearch.results(for: searchText)
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var sidebar: some View {
        List(selection: sidebarSelection) {
            if isSearching {
                let results = searchResults
                if results.isEmpty {
                    Text("No Results")
                        .foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 24)
                        .selectionDisabled()
                }
                ForEach(results) { result in
                    Section {
                        sidebarRow(result.section)
                        ForEach(result.entries) { entry in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(entry.title).lineLimit(1)
                                if let card = entry.card, card != entry.title {
                                    Text(card)
                                        .font(Theme.Font.ui(11))
                                        .foregroundStyle(Theme.textSecondary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.leading, 30)
                            .tag(SettingsSidebarItem.result(entry.id))
                            .accessibilityLabel("\(entry.title), in \(result.section.rawValue) settings")
                        }
                    }
                }
            } else {
                Section { appSummary }
                ForEach(SettingsSection.sidebarGroups, id: \.self) { group in
                    Section {
                        ForEach(group) { sidebarRow($0) }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) {
            SettingsSearchField(text: $searchText, isFocused: $isSearchFocused)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 6)
        }
    }

    private func sidebarRow(_ item: SettingsSection) -> some View {
        Label {
            Text(item.rawValue)
        } icon: {
            SettingsSectionIcon(section: item)
        }
        .padding(.vertical, 2)
        .tag(SettingsSidebarItem.section(item))
        .accessibilityLabel("\(item.rawValue) settings")
    }

    /// The app's own row at the top of the sidebar, where System Settings shows the account.
    private var appSummary: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 36, height: 36)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(MyTermChannel.active.displayName)
                    .font(Theme.Font.ui(13, weight: .semibold))
                Text(model.updates.currentVersion)
                    .font(Theme.Font.ui(11))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(.vertical, 4)
        .selectionDisabled()
        .accessibilityElement(children: .combine)
    }

    private var sidebarSelection: Binding<SettingsSidebarItem?> {
        Binding(
            get: {
                if isSearching { return selectedResultID.map { .result($0) } ?? .section(section) }
                return .section(section)
            },
            set: { item in
                switch item {
                case .section(let target):
                    selectedResultID = nil
                    navigate(to: target)
                case .result(let id):
                    guard let entry = SettingsSearch.index.first(where: { $0.id == id }) else { return }
                    selectedResultID = id
                    if entry.isGlobalOnly, scope != .global {
                        scopeWorkspaceID = scopeWorkspace?.id
                        scopeFolderID = scopeFolder?.id
                        model.prepareSettings(for: .global)
                    }
                    navigate(to: entry.section, card: entry.card, keepsResult: true)
                case nil:
                    break
                }
            }
        )
    }

    /// Command-1 through Command-6 open the pages in sidebar order, and Command-F moves to search.
    private var sectionShortcuts: some View {
        Group {
            ForEach(SettingsSection.allCases) { item in
                Button("") { navigate(to: item) }
                    .keyboardShortcut(KeyEquivalent(Character(String(item.index + 1))), modifiers: .command)
            }
            Button("") { isSearchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }

    /// Opens a page. Only selecting a search result keeps that result selected; any other
    /// navigation, even to the page already shown, selects the page itself.
    private func navigate(to target: SettingsSection, card: String? = nil, keepsResult: Bool = false) {
        if !keepsResult { selectedResultID = nil }
        history.visit(target)
        scrollRequest = ScrollRequest(card: card)
    }

    private func navigateInHistory(_ move: (inout SettingsHistory) -> Void) {
        move(&history)
        selectedResultID = nil
        scrollRequest = ScrollRequest(card: nil)
    }

    // MARK: Detail

    private static let topAnchor = "settings-top"

    private var detail: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    settingsHeader
                        .id(Self.topAnchor)
                    switch section {
                    case .general: generalSettings
                    case .terminal: terminalSettings
                    case .browser: browserSettings
                    case .agents: agentSettings
                    case .conversations: conversationSettings
                    case .companion: CompanionSettingsView(companion: model.companionHost)
                    case .permissions: PermissionsSettingsView(serverProbe: model.serverPermissionProbe)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.top, 12)
                .padding(.bottom, 28)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .environment(\.settingsHighlightedCard, highlightedCard)
            .task(id: scrollRequest?.token) {
                guard let request = scrollRequest else { return }
                highlightedCard = nil
                // Let the new page lay out before asking it to scroll. A newer request cancels this
                // one, and only the newest may scroll.
                do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(request.card ?? Self.topAnchor, anchor: .top)
                }
                guard let card = request.card else { return }
                withAnimation(.easeOut(duration: 0.2)) { highlightedCard = card }
                do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
                withAnimation(.easeOut(duration: 0.6)) { highlightedCard = nil }
            }
        }
        .background(Theme.windowGround)
        .navigationTitle(section.rawValue)
    }

    private var scope: TerminalSettingsScope {
        model.settingsScope
    }

    private var scopeWorkspace: Workspace? {
        if case .folder(let folderID) = scope {
            let selectedWorkspace = model.selectedWorkspace
            if selectedWorkspace.folderID == folderID { return selectedWorkspace }
            let workspaces = model.workspaces.filter { $0.folderID == folderID }
            // The sidebar puts pinned workspaces before the remaining stored order.
            return workspaces.first(where: \.isPinned) ?? workspaces.first
        }
        if case .workspace(let id) = scope,
           let workspace = model.workspaces.first(where: { $0.id == id }) { return workspace }
        if let id = scopeWorkspaceID,
           let workspace = model.workspaces.first(where: { $0.id == id }) { return workspace }
        return model.selectedWorkspace
    }

    private var scopeFolder: WorkspaceFolder? {
        if case .folder(let id) = scope { return model.folders.first(where: { $0.id == id }) }
        let folderID: WorkspaceFolderID?
        if case .workspace = scope { folderID = scopeWorkspace?.folderID }
        else { folderID = scopeFolderID ?? scopeWorkspace?.folderID }
        return model.folders.first(where: { $0.id == folderID })
    }

    private var settingsHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            if section != .permissions {
                Text(section.isScoped ? settingsHeaderDescription : "Applies to the whole app.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
            }
            if section.isScoped {
                HStack(spacing: 4) {
                    scopeButton(.global) { Text("Global") }
                    if let folder = scopeFolder {
                        scopeButton(.folder(folder.id)) {
                            Image(systemName: "folder.fill").foregroundStyle(folder.color.swiftUIColor)
                            Text(folder.title)
                        }
                    }
                    if let workspace = scopeWorkspace {
                        scopeButton(.workspace(workspace.id)) {
                            if let emoji = workspace.emoji { Text(emoji) }
                            Text(workspace.title)
                        }
                    }
                }
                .padding(4)
                .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 8))
                .padding(.top, 8)
                .accessibilityLabel("Settings scope")
            }
        }
    }

    private func scopeButton<Content: View>(_ target: TerminalSettingsScope,
                                            @ViewBuilder content: () -> Content) -> some View {
        Button {
            scopeWorkspaceID = scopeWorkspace?.id
            scopeFolderID = scopeFolder?.id
            model.prepareSettings(for: target)
        } label: {
            HStack(spacing: 7, content: content)
                .lineLimit(1)
                .font(Theme.Font.ui(12))
                .padding(.horizontal, 10)
                .frame(height: 28)
        }
        .buttonStyle(SettingsSelectableButtonStyle(isSelected: scope == target, cornerRadius: 6))
        .accessibilityAddTraits(scope == target ? .isSelected : [])
    }

    private var settingsHeaderDescription: String {
        switch scope {
        case .global:
            section == .general
                ? "Applies to the whole app. What a new workspace or pane opens with can differ by folder or workspace."
                : "Defaults for every folder and workspace."
        case .folder:
            "Overrides for workspaces in \(scopeFolder?.title ?? "this folder")."
        case .workspace:
            "Overrides for this workspace only."
        }
    }

    private var updatesFootnote: String {
        var lines = ["Checks for updates daily when automatic checks are on."]
        if let command = model.updates.upgradeCommand {
            lines.append("Updating runs `\(command)` in the update dialog. Restart immediately or wait for hook-connected agents to finish.")
        } else {
            lines.append(model.updates.supportsInAppInstallation
                ? "Downloads are verified and staged before restart. Switching channels keeps your configuration; entering beta saves a stable rollback snapshot."
                : "Open the release page to install an available update.")
        }
        if let checked = model.updates.lastCheckedAt {
            lines.append("Last checked \(checked.formatted(date: .abbreviated, time: .shortened)).")
        }
        return lines.joined(separator: " ")
    }

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 24) {
            if scope == .global {
                SettingsCard("Default terminal") {
                    Text("Open scripts, executable files, and SSH links in MyTerm. Launch requests reuse the existing MyTerm window.")
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)

                    Button(defaultTerminal.isDefault ? "MyTerm Is the Default" : "Make MyTerm the Default") {
                        defaultTerminal.makeDefault()
                    }
                    .disabled(defaultTerminal.isDefault || defaultTerminal.state == .registering)

                    if case .failed(let message) = defaultTerminal.state {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(Theme.Font.ui(12))
                            .foregroundStyle(.red)
                            .accessibilityLabel("Default terminal error: \(message)")
                    }

                }

                SettingsCard("Closed tabs") {
                    Toggle("Reopen closed tabs", isOn: $reopensClosedItems)
                    .toggleStyle(SettingsSwitchToggleStyle())

                    Text("Tabs > Reopen Closed Tab (⇧⌘T), and ⌘Z while a terminal has focus, bring back the last closed tab or workspace. MyTerm keeps the last 25 closes.")
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)
                }

                SettingsCard("Links from other apps") {
                    Toggle("Allow new-tab links", isOn: Binding(
                        get: { model.store.globalSettings.acceptsNewTabLinks },
                        set: { isAllowed in
                            model.updateGlobalSettings { $0.acceptsNewTabLinks = isAllowed }
                            if isAllowed { model.prepareNewTabLinkToken() }
                        }
                    ))
                    .toggleStyle(SettingsSwitchToggleStyle())

                    Text("Let scripts and websites request a terminal tab or command. MyTerm asks before opening each link.")
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if model.store.globalSettings.acceptsNewTabLinks {
                        Text("To skip the question, add &token= with the contents of this file. Only you can read it, and a web page cannot.")
                            .font(Theme.Font.ui(12))
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack {
                            Text(model.newTabLinkTokenURL.path)
                                .font(Theme.Font.ui(12))
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("Show in Finder") {
                                model.prepareNewTabLinkToken()
                                NSWorkspace.shared.activateFileViewerSelecting([model.newTabLinkTokenURL])
                            }
                        }
                    }

                }
            }

            workspacesCard

            if scope == .global, let loginStart = model.serverLoginStart {
                SettingsCard("Server") {
                    Toggle("Start the MyTerm server at login", isOn: Binding(
                        get: { loginStart.isEnabled },
                        set: { loginStart.set($0) }
                    ))
                    .toggleStyle(SettingsSwitchToggleStyle())

                    Text("Your phone and other Macs can reach this Mac after a restart without MyTerm being open. Running terminals are not affected by changing this.")
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)

                    if let error = loginStart.errorDescription {
                        Text(error).font(Theme.Font.ui(12)).foregroundStyle(Theme.danger)
                    }
                }
            }

            if scope == .global {
                SettingsCard("Updates") {
                    LabeledContent("Release channel") {
                        Picker("Release channel", selection: Binding(
                            get: { model.updates.selectedChannel },
                            set: { channel in
                                if channel == .stable, model.needsProductionRelayBeforeStable {
                                    showingProductionRelayRequirement = true
                                } else {
                                    model.changeUpdateChannel(channel)
                                }
                            }
                        )) {
                            ForEach(UpdateCheck.Channel.allCases, id: \.self) { channel in
                                Text(channel.title).tag(channel)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    .disabled(model.updates.installation == .running || model.updates.isPreparingRestart
                              || model.updates.serverActivationInFlight)
                    .alert("Move to the Production relay first", isPresented: $showingProductionRelayRequirement) {
                        Button("Companion Settings") { navigate(to: .companion) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text(AppModel.productionRelayBeforeStableMessage)
                    }

                    Toggle("Check for updates automatically", isOn: Binding(
                        get: { model.updates.automaticallyChecks },
                        set: { model.updates.automaticallyChecks = $0 }
                    ))
                    .toggleStyle(SettingsSwitchToggleStyle())

                    LabeledContent("Installed") {
                        Text(MyTermChannel.active == .development
                            ? "\(model.updates.currentVersion) (Development)"
                            : AppBuildDisplay.installed(model.updates.currentVersion,
                                channel: model.updates.installedChannel,
                                build: Bundle.main.buildVersionString))
                            .foregroundStyle(Theme.textSecondary)
                    }

                    HStack {
                        Button("Check Now") { model.checkForUpdates() }
                        if case .checking = model.updates.status {
                            ProgressView().controlSize(.small)
                        }
                        Spacer()
                    }

                    if let serverStatus = model.updates.serverUpdateStatus {
                        LabeledContent("Local server") { Text(serverStatus).textSelection(.enabled) }
                    }
                    if model.updates.canRetryServerUpdate {
                        Button("Retry Server Update") { Task { await model.updates.retryServerUpdate() } }
                    }

                    Text(updatesFootnote)
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private var workspacesCard: some View {
        SettingsCard("Workspaces") {
            if scope == .global {
                Toggle("Show workspace numbers while ⌘ is held", isOn: $showsWorkspaceNumbers)
                    .toggleStyle(SettingsSwitchToggleStyle())

                Text("Holding ⌘ on its own shows ⌘1 to ⌘9 beside the workspaces those keys select.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
            }

            ScopedSettingRow(
                model: model,
                scope: scope,
                title: "New workspace opens with",
                global: \TerminalPreferences.newWorkspaceContent,
                override: \TerminalPreferencesOverrides.newWorkspaceContent
            ) { value in
                NewPaneContentControl(
                    title: "New workspace opens with", value: value, offersConversation: model.offersConversations)
            }

            ScopedSettingRow(
                model: model,
                scope: scope,
                title: "New pane opens with",
                global: \TerminalPreferences.newPaneContent,
                override: \TerminalPreferencesOverrides.newPaneContent
            ) { value in
                NewPaneContentControl(
                    title: "New pane opens with", value: value, offersConversation: model.offersConversations)
            }

            if !model.offersConversations {
                Text("Turn on Use conversations (beta) in [Conversations](myterm-settings:conversations) to choose Conversation.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .environment(\.openURL, OpenURLAction { _ in
                        navigate(to: .conversations, card: "Conversations")
                        return .handled
                    })
            }
        }
    }

    private var conversationSettings: some View {
        VStack(alignment: .leading, spacing: 24) {
            if scope == .global {
                SettingsCard("Conversations") {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Use conversations (beta)").font(Theme.Font.ui(13, weight: .medium))
                            Text("Talk to an agent as a readable conversation instead of a terminal. The MyTerm server runs it. Turning this off only hides the ways to start a new one.")
                                .font(Theme.Font.ui(12))
                                .foregroundStyle(Theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if model.conversations.isEnabling {
                            ProgressView().controlSize(.small)
                        }
                        Toggle("Use conversations (beta)", isOn: Binding(
                            get: { model.offersConversations },
                            set: { isOn in Task { await model.setUsesConversations(isOn) } }
                        ))
                        .labelsHidden()
                        .disabled(model.conversations.isEnabling)
                    }
                    if model.offersConversations {
                        Toggle(isOn: Binding(
                            get: { model.store.globalSettings.allowsFullConversationAccess },
                            set: { model.setAllowsFullConversationAccess($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Allow full access").font(Theme.Font.ui(13, weight: .medium))
                                Text("Lets agents run without approval prompts. Codex also runs without a sandbox. Any device that can reach this server can then start one.")
                                    .font(Theme.Font.ui(12))
                                    .foregroundStyle(Theme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .toggleStyle(SettingsSwitchToggleStyle())
                        if model.store.globalSettings.allowsFullConversationAccess {
                            Toggle(isOn: Binding(
                                get: { model.store.globalSettings.approvesAllInFullAccess },
                                set: { model.setApprovesAllInFullAccess($0) }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Approve everything in full access").font(Theme.Font.ui(13, weight: .medium))
                                    Text("Also says yes when your own hooks or ask rules want a check. Plans, questions and checks your organisation requires still come to you.")
                                        .font(Theme.Font.ui(12))
                                        .foregroundStyle(Theme.textSecondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .toggleStyle(SettingsSwitchToggleStyle())
                        }
                        Toggle(isOn: Binding(
                            get: { model.store.globalSettings.unifiesSkillTrigger },
                            set: { model.setUnifiesSkillTrigger($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Use / for skills in every agent (beta)").font(Theme.Font.ui(13, weight: .medium))
                                Text("Type / for skills in Codex as you do in Claude Code. MyTerm sends them to Codex as $skill.")
                                    .font(Theme.Font.ui(12))
                                    .foregroundStyle(Theme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .toggleStyle(SettingsSwitchToggleStyle())
                        Toggle(isOn: Binding(
                            get: { model.store.globalSettings.usesConversationReadingWidth },
                            set: { model.setUsesConversationReadingWidth($0) }
                        )) {
                            Text("Keep conversations to a reading width").font(Theme.Font.ui(13, weight: .medium))
                        }
                        .toggleStyle(SettingsSwitchToggleStyle())
                    }
                }
            }

            if model.offersConversations {
                SettingsCard("New conversations") {
                    ScopedSettingRow(
                        model: model,
                        scope: scope,
                        title: "Default agent",
                        global: \TerminalPreferences.defaultConversationAgent,
                        override: \TerminalPreferencesOverrides.defaultConversationAgent
                    ) { value in
                        Picker("Default agent", selection: value) {
                            Text("Claude Code").tag(ConversationAgent.claude)
                            Text("Codex").tag(ConversationAgent.codex)
                            Text("Grok").tag(ConversationAgent.grok)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }

                    ForEach(conversationAgents, id: \.self) { agent in
                        conversationDefaultsGroup(agent)
                    }

                    if !model.store.globalSettings.conversationSetupScript.isEmpty {
                        ScopedSettingRow(
                            model: model,
                            scope: scope,
                            title: "Start in a new worktree",
                            caption: "A worktree is made by your session setup script.",
                            global: \TerminalPreferences.conversationWorktree,
                            override: \TerminalPreferencesOverrides.conversationWorktree
                        ) { value in
                            Picker("Start in a new worktree", selection: value) {
                                Text("Setup script decides").tag(ConversationWorktreeDefault.script)
                                Text("On").tag(ConversationWorktreeDefault.on)
                                Text("Off").tag(ConversationWorktreeDefault.off)
                            }
                            .labelsHidden()
                            .fixedSize()
                        }
                    }

                    if scope == .global {
                        ConversationSetupScriptField(model: model)
                    }
                }
            } else if scope != .global {
                Text("Turn on Use conversations (beta) in the Global settings to choose how new conversations start.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    /// Every agent's defaults can be edited, the default agent's first.
    private var conversationAgents: [ConversationAgent] {
        let agents: [ConversationAgent] = [.claude, .codex, .grok]
        guard let first = model.resolvedSettings(for: scope)?.defaultConversationAgent,
              agents.contains(first) else { return agents }
        return [first] + agents.filter { $0 != first }
    }

    private func conversationDefaultsGroup(_ agent: ConversationAgent) -> some View {
        ConversationDefaultsRows(model: model, scope: scope, agent: agent)
            // The two trade places when the default agent changes; each keeps its own answer.
            .id(agent.value)
    }

    private var agentSettings: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsCard("Activity hooks") {
                Text("Show agent activity beside a running tab. Choose the icons and colours for working, finished, and question states below.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)

                hookButton(for: claudeHooks)
                hookButton(for: codexHooks)
                hookButton(for: antigravityHooks)
                hookButton(for: grokHooks)

                Text("Restart an agent session after installing or removing its hook. Removing a hook restores its previous settings.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
                    .help("Hooks report activity from inside MyTerm. Antigravity also reports permission dialogs through its status callback.")
            }

            SettingsCard("When an agent needs you") {
                Toggle("Notify when an agent needs you", isOn: Binding(
                    get: { model.agentNotifications.isEnabled },
                    set: { isEnabled in
                        model.agentNotifications.isEnabled = isEnabled
                        // macOS only shows the permission prompt on request, so ask at the moment
                        // the user says yes rather than at launch.
                        if isEnabled {
                            model.agentNotificationPoster.requestAuthorization()
                        }
                    }
                ))
                .toggleStyle(SettingsSwitchToggleStyle())

                LabeledContent("Name the notification after") {
                    Picker("Name the notification after", selection: Binding(
                        get: { model.agentNotifications.naming },
                        set: { model.agentNotifications.naming = $0 }
                    )) {
                        ForEach(AgentNotificationNaming.allCases, id: \.self) { naming in
                            Text(naming.label).tag(naming)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .disabled(!model.agentNotifications.isEnabled)

                Text("Banners appear while MyTerm is in the background. Select a banner to open its tab.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)

                Toggle("Show the agent bell in the toolbar", isOn: Binding(
                    get: { model.store.globalSettings.showsAgentNotificationBell },
                    set: { isShown in model.updateGlobalSettings { $0.showsAgentNotificationBell = isShown } }
                ))
                .toggleStyle(SettingsSwitchToggleStyle())

                Text("MyTerm keeps the activity list when you hide the bell.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)

                Toggle("Group the session inbox by status", isOn: $groupsInboxByStatus)
                .toggleStyle(SettingsSwitchToggleStyle())

                Text("Shows working sessions above done sessions, with the time of each agent's last change.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)

                Toggle("Show the inbox in the sidebar", isOn: $showsInboxInSidebar)

                Text("The inbox button switches the sidebar between your workspaces and the inbox, instead of opening a separate sheet.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)

                Toggle("Show what working agents are doing", isOn: $readsProgramStatus)
                .toggleStyle(SettingsSwitchToggleStyle())

                Text("Agents that support the terminal status protocol, such as Claude Code, report their state and a short line about their current work. The line scrolls in the session inbox, and the state catches permission prompts and interrupted turns that hooks miss. Applies to agents started after you change it.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
            }

            SettingsCard("Indicators") {
                AgentIndicatorPicker(
                    title: "Working",
                    caption: "The agent is busy. Steady motion that never asks for anything.",
                    icon: Binding(
                        get: { model.store.globalSettings.workingIndicatorIcon },
                        set: { value in model.updateGlobalSettings { $0.workingIndicatorIcon = value } }
                    ),
                    color: Binding(
                        get: { model.store.globalSettings.workingIndicatorColor },
                        set: { value in model.updateGlobalSettings { $0.workingIndicatorColor = value } }
                    ),
                    displayName: { $0.displayName },
                    reset: {
                        model.updateGlobalSettings {
                            $0.workingIndicatorIcon = .stirringCook
                            $0.workingIndicatorColor = .gray
                        }
                    }
                ) { icon, color, side in
                    AgentStateGlyph(working: icon, color: color, side: side)
                }
                AgentIndicatorPicker(
                    title: "Finished",
                    caption: "The agent finished its turn. Shown until you open the tab.",
                    icon: Binding(
                        get: { model.store.globalSettings.finishedIndicatorIcon },
                        set: { value in model.updateGlobalSettings { $0.finishedIndicatorIcon = value } }
                    ),
                    color: Binding(
                        get: { model.store.globalSettings.finishedIndicatorColor },
                        set: { value in model.updateGlobalSettings { $0.finishedIndicatorColor = value } }
                    ),
                    displayName: { $0.displayName },
                    reset: {
                        model.updateGlobalSettings {
                            $0.finishedIndicatorIcon = .tickDraw
                            $0.finishedIndicatorColor = .blue
                        }
                    }
                ) { icon, color, side in
                    AgentStateGlyph(finished: icon, color: color, side: side)
                }
                AgentIndicatorPicker(
                    title: "Question",
                    caption: "The agent is waiting on you. Animated so it catches your eye, and stays until you answer.",
                    icon: Binding(
                        get: { model.store.globalSettings.questionIndicatorIcon },
                        set: { value in model.updateGlobalSettings { $0.questionIndicatorIcon = value } }
                    ),
                    color: Binding(
                        get: { model.store.globalSettings.questionIndicatorColor },
                        set: { value in model.updateGlobalSettings { $0.questionIndicatorColor = value } }
                    ),
                    displayName: { $0.displayName },
                    reset: {
                        model.updateGlobalSettings {
                            $0.questionIndicatorIcon = .pulsingBubble
                            $0.questionIndicatorColor = .purple
                        }
                    }
                ) { icon, color, side in
                    AgentStateGlyph(question: icon, color: color, side: side)
                }
            }

            SettingsCard("Sessions") {
                GlobalSettingRow(
                    model: model,
                    title: "Restore agent sessions",
                    caption: "A pane running Claude Code, Codex, Antigravity or Grok rejoins its conversation on the next launch, using the agent's own resume command. A pane left at its shell prompt comes back to a shell prompt. Install the hooks above so MyTerm can save the conversation identifier.",
                    setting: \.restoresAgentSessions
                )

                GlobalSettingRow(
                    model: model,
                    title: "Name tabs after agent sessions",
                    caption: "A tab takes the conversation title reported by its agent. A tab you named keeps your name; Claude Code also receives that custom name when its conversation is restored. Leaving the agent puts the tab back to Terminal. This needs the hooks above.",
                    setting: \.namesTabsFromAgentSessions
                )
                GlobalSettingRow(
                    model: model,
                    title: "Show the agent's icon when it's idle",
                    setting: \.showsIdleAgentIcon
                )
                GlobalSettingRow(
                    model: model,
                    title: "Show which Claude account is in use",
                    caption: "A workspace running Claude Code as another account, for example through CLAUDE_CONFIG_DIR set by direnv, shows that account in the sidebar. Hovering a Claude tab always names its account. This needs the hooks above.",
                    setting: \.showsClaudeAccount
                )
                GlobalSettingRow(
                    model: model,
                    title: "Show the default account too",
                    caption: "Also badge workspaces signed in through ~/.claude, so every Claude workspace says who it runs as.",
                    setting: \.showsDefaultClaudeAccount
                )
                .disabled(!model.store.globalSettings.showsClaudeAccount)
                LabeledContent("Name the account by") {
                    Picker("Name the account by", selection: Binding(
                        get: { model.store.globalSettings.claudeAccountLabel },
                        set: { label in model.updateGlobalSettings { $0.claudeAccountLabel = label } }
                    )) {
                        ForEach(ClaudeAccountLabel.allCases, id: \.self) { label in
                            Text(Self.title(for: label)).tag(label)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .disabled(!model.store.globalSettings.showsClaudeAccount)
                Text("Profile name uses the CLAUDE_CONFIG_DIR folder, which tells apart two sign-ins in the same organization. Both label styles show the standard sign-in as “default”.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
                HStack(spacing: 8) {
                    AgentIdentityIcon(identity: .claude).frame(width: 16, height: 16)
                    Text("Claude Code")
                    AgentIdentityIcon(identity: .codex).frame(width: 16, height: 16)
                    Text("Codex")
                    AgentIdentityIcon(identity: .antigravity).frame(width: 16, height: 16)
                    Text("Antigravity")
                    AgentIdentityIcon(identity: .grok).frame(width: 16, height: 16)
                    Text("Grok")
                }
                .font(Theme.Font.ui(12))
                .foregroundStyle(Theme.textSecondary)
                Text("Sits where the cook goes on the workspace and tab, so it shows only while the cook is away. Other programs show nothing.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)

            }
        }
    }

    @ViewBuilder
    private func hookButton(for hooks: AgentHooksController) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(hooks.target.displayName)
                Text(hooks.target.fileDescription)
                    .font(Theme.Font.mono(12))
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer(minLength: 8)
            switch hooks.state {
            case .installed:
                Text("Installed")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.success)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Theme.success.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                Button("Remove") { hooks.remove() }
                    .accessibilityLabel("Remove hooks from \(hooks.target.displayName)")
            case .notInstalled, .failed:
                Text("Not installed")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 6))
                Button("Set Up Hooks") { hooks.install() }
                    .accessibilityLabel("Set up \(hooks.target.displayName) hooks")
            }
        }

        if case .failed(let message) = hooks.state {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(Theme.Font.ui(12))
                .foregroundStyle(.red)
                .accessibilityLabel("\(hooks.target.displayName) hooks error: \(message)")
        }
    }

    private var terminalSettings: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsCard("Text and color") {
                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Font",
                    global: \TerminalPreferences.fontPostScriptName,
                    override: \TerminalPreferencesOverrides.fontPostScriptName
                ) { value in
                    Picker("Font", selection: value) {
                        ForEach(TerminalFontCatalog.fontNames(including: value.wrappedValue), id: \.self) { fontName in
                            Text(TerminalFontCatalog.displayName(for: fontName)).tag(fontName)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 250)
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Font size",
                    global: \TerminalPreferences.fontSize,
                    override: \TerminalPreferencesOverrides.fontSize
                ) { value in
                    HStack(spacing: 8) {
                        Slider(
                            value: value,
                            in: TerminalPreferences.fontSizeRange,
                            step: 1
                        )
                        .frame(width: 150)

                        TextField("", value: value, format: .number.precision(.fractionLength(0)))
                            .frame(width: 48)
                            .multilineTextAlignment(.trailing)
                            .modifier(SettingsFieldOutline())
                            .accessibilityLabel("Font size in points")
                    }
                }

                if let settings = model.resolvedSettings(for: scope) {
                    Text(TerminalFontCatalog.previewText(for: settings.fontPostScriptName))
                        .font(.custom(settings.fontPostScriptName, size: CGFloat(settings.fontSize)))
                        .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                        .padding(.horizontal, 10)
                        .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityLabel("Terminal font preview")

                    if !TerminalFontCatalog.isAvailable(settings.fontPostScriptName) {
                        Label(
                            "\(settings.fontPostScriptName) is unavailable. Terminals will use the system monospaced font until you choose an installed font.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(.orange)
                    } else if !TerminalFontCatalog.supportsPowerlineSymbols(settings.fontPostScriptName) {
                        Label(
                            "This font does not include common Powerline and Nerd Font symbols. Choose a patched monospaced font if your prompt shows missing-glyph boxes.",
                            systemImage: "character.book.closed.fill"
                        )
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(.orange)
                    }
                }

                Text("Only installed fixed-pitch fonts are shown. If a saved font is unavailable, MyTerm uses the system monospaced font.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Appearance",
                    global: \TerminalPreferences.terminalAppearance,
                    override: \TerminalPreferencesOverrides.terminalAppearance
                ) { value in
                    Picker("Appearance", selection: value) {
                        ForEach(MyTermCore.TerminalAppearance.allCases, id: \.self) { appearance in
                            Text(appearance.settingsLabel).tag(appearance)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Color theme",
                    global: \TerminalPreferences.terminalTheme,
                    override: \TerminalPreferencesOverrides.terminalTheme
                ) { value in
                    Picker("Color theme", selection: value) {
                        ForEach(TerminalTheme.allCases, id: \.self) { theme in
                            Text(theme.settingsLabel).tag(theme)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                }
            }

            SettingsCard("New sessions") {
                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Shell",
                    global: \TerminalPreferences.shell,
                    override: \TerminalPreferencesOverrides.shell
                ) { value in
                    ShellSettingControl(value: value)
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Working directory",
                    global: \TerminalPreferences.newSessionWorkingDirectory,
                    override: \TerminalPreferencesOverrides.newSessionWorkingDirectory
                ) { value in
                    WorkingDirectorySettingControl(value: value)
                }

                if let customShellWarning {
                    Label(customShellWarning, systemImage: "exclamationmark.triangle.fill")
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(.orange)
                }
            }

            SettingsCard("Behavior") {
                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Scrollback lines",
                    global: \TerminalPreferences.scrollbackLines,
                    override: \TerminalPreferencesOverrides.scrollbackLines
                ) { value in
                    TextField("Scrollback lines", value: value, format: .number)
                        .frame(width: 100)
                        .multilineTextAlignment(.trailing)
                        .modifier(SettingsFieldOutline())
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Cursor shape",
                    global: \TerminalPreferences.cursorShape,
                    override: \TerminalPreferencesOverrides.cursorShape
                ) { value in
                    let resolved = model.resolvedSettings(for: scope) ?? TerminalPreferences.default
                    CursorShapePicker(
                        selection: value,
                        fontName: resolved.fontPostScriptName,
                        blinks: resolved.cursorBlink
                    )
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Blink cursor",
                    global: \TerminalPreferences.cursorBlink,
                    override: \TerminalPreferencesOverrides.cursorBlink
                ) { value in
                    Toggle("Blink cursor", isOn: value)
                        .labelsHidden()
                }

                // Global only: how this Mac draws has no per-workspace meaning.
                if scope == .global {
                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("GPU rendering (experimental)").font(Theme.Font.ui(13, weight: .medium))
                            Text("Draws terminals with Metal. Turn off if text looks wrong.")
                                .font(Theme.Font.ui(12))
                                .foregroundStyle(Theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Toggle("GPU rendering (experimental)", isOn: Binding(
                            get: { model.store.globalSettings.gpuRendering },
                            set: { isOn in model.updateGlobalSettings { $0.gpuRendering = isOn } }
                        ))
                        .labelsHidden()
                    }
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Use Option as Meta",
                    global: \TerminalPreferences.optionAsMeta,
                    override: \TerminalPreferencesOverrides.optionAsMeta
                ) { value in
                    Toggle("Use Option as Meta", isOn: value)
                        .labelsHidden()
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Shell line editing",
                    caption: "Shift-Option word selection uses the configured shell editing mode. Choose Vi to leave those keys to a vi-mode shell.",
                    global: \TerminalPreferences.lineEditingMode,
                    override: \TerminalPreferencesOverrides.lineEditingMode
                ) { value in
                    Picker("Shell line editing", selection: value) {
                        ForEach(TerminalLineEditingMode.allCases, id: \.self) { mode in
                            Text(mode.settingsLabel).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
            }
        }
    }

    private var browserSettings: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsCard("Sign-ins and cookies") {
                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Share browser sign-ins with companion devices",
                    caption: "When off, this Mac does not share cookies for browser profiles used by Companion.",
                    global: \TerminalPreferences.sharesBrowserSignInsWithCompanion,
                    override: \TerminalPreferencesOverrides.sharesBrowserSignInsWithCompanion
                ) { value in
                    Toggle("Share sign-ins", isOn: value).labelsHidden()
                }
                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Browser data",
                    caption: "New tabs use this scope for sign-ins and cookies. Existing tabs keep their current settings.",
                    global: \TerminalPreferences.browserDataScope,
                    override: \TerminalPreferencesOverrides.browserDataScope
                ) { value in
                    Picker("Browser data", selection: value) {
                        ForEach([BrowserDataScope.appWide, .folder, .workspace, .projectDirectory], id: \.self) { dataScope in
                            Text(dataScope.browserDataScopeLabel).tag(dataScope)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 220)
                }
                if let signIns = model.browserSignIns {
                    ForEach(model.remotePanes.servers, id: \.id) { server in
                        if let serverClient = try? model.remotePanes.server(server.id),
                           let client = serverClient.client {
                            LabeledContent(server.name) {
                                BrowserSignInSettings(signIns: signIns, serverID: server.id,
                                                      serverName: server.name, client: client)
                            }
                        }
                    }
                }
                if model.serverAccount?.isReady == true, !model.companionHost.isJoinedMac {
                    Button("Clear denials from removed devices…") {
                        Task {
                            await model.serverAccount?.refreshDevices()
                            if model.serverAccount?.devicesError == nil { confirmsObsoleteBrowserDenials = true }
                        }
                    }
                    .help("Use the current server device list to remove denials owned by devices that were removed.")
                    .confirmationDialog("Clear denials from removed devices?", isPresented: $confirmsObsoleteBrowserDenials) {
                        Button("Clear obsolete denials") {
                            guard !model.companionHost.isJoinedMac, let sync = model.accountWorkspaces, let devices = model.serverAccount?.devices, !devices.isEmpty else { return }
                            Task {
                                do { _ = try await sync.clearObsoleteBrowserDenials(knownEndpointIDs: Set(devices.map(\.id))) }
                                catch { model.errorDescription = "Couldn’t clear obsolete browser denials: \(error.localizedDescription)" }
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Only denials from devices absent from this server's current approved-device list will be removed. Active devices keep their own policy.")
                    }
                }
            }

            SettingsCard("Links from terminals") {
                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Open web links in",
                    caption: "Use this browser for links from terminals and web addresses handed to MyTerm when no rule matches. New Browser Tab opens in MyTerm.",
                    global: \TerminalPreferences.webLinkDestination,
                    override: \TerminalPreferencesOverrides.webLinkDestination
                ) { value in
                    WebLinkDestinationPicker(
                        title: "Open web links in",
                        destination: value,
                        installedBrowsers: installedBrowsers
                    )
                    .frame(width: 220)
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Browser rules",
                    caption: "Choose a browser for a specific domain or path.",
                    global: \TerminalPreferences.webLinkRules,
                    override: \TerminalPreferencesOverrides.webLinkRules
                ) { value in
                    WebLinkRulesControl(rules: value, installedBrowsers: installedBrowsers)
                        .id(scope)
                }
            }

            SettingsCard("File links") {
                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Browser file patterns",
                    caption: "Enter one pattern per line.",
                    global: \TerminalPreferences.browserFilePatterns,
                    override: \TerminalPreferencesOverrides.browserFilePatterns
                ) { value in
                    FilePatternsEditor(
                        patterns: value,
                        accessibilityLabel: "Patterns for files opened in MyTerm",
                        height: 56
                    )
                    .id(scope)
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Run JavaScript in local pages",
                    caption: "Let local HTML files run scripts. Changing this reloads open local pages.",
                    global: \TerminalPreferences.allowsLocalFileJavaScript,
                    override: \TerminalPreferencesOverrides.allowsLocalFileJavaScript
                ) { value in
                    Toggle("Run JavaScript in local pages", isOn: value)
                        .labelsHidden()
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Open text files with",
                    global: \TerminalPreferences.textFileOpenCommand,
                    override: \TerminalPreferencesOverrides.textFileOpenCommand
                ) { value in
                    TextField("Command", text: value)
                        .labelsHidden()
                        .frame(width: 260)
                        .modifier(SettingsFieldOutline())
                        .accessibilityLabel("Command for opening text files")
                }

                ScopedSettingRow(
                    model: model,
                    scope: scope,
                    title: "Text file patterns",
                    caption: "Browser patterns are checked first and open in MyTerm. Text patterns use the command above; unmatched files open in the default macOS application. Enter one pattern per line: use *.json for an extension, or a literal name such as Dockerfile or .gitignore. Put {file} where the quoted path belongs, or MyTerm appends it. Leave the command empty to open matching text files externally.",
                    global: \TerminalPreferences.nativeTextFilePatterns,
                    override: \TerminalPreferencesOverrides.nativeTextFilePatterns
                ) { value in
                    FilePatternsEditor(patterns: value)
                        .id(scope)
                }
            }

            SettingsCard("Passkeys · whole app", dimmed: scope != .global) {
                Text(passkeyDescription)
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)

                if passkeyAccess.state == .notDetermined {
                    Button("Allow Passkey Access") {
                        passkeyAccess.requestAccess()
                    }
                }

                Text("Passkey access applies to the signed app and is not inherited by folders or workspaces.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var passkeyDescription: String {
        switch passkeyAccess.state {
        case .unavailable:
            return "Not enabled in this build. MyTerm never stores passkeys; a signed build needs Apple's browser entitlement to pass requests to your credential provider."
        case .notDetermined:
            return "MyTerm never stores passkeys. Allow access so WebKit can pass website requests to your chosen credential provider."
        case .denied:
            return "Passkey access is denied. MyTerm never stores passkeys; macOS and your chosen credential provider handle them."
        case .authorized:
            return "Enabled. MyTerm passes website requests to macOS and never stores passkeys; your chosen credential provider handles them."
        }
    }

    private var customShellWarning: String? {
        guard let settings = model.resolvedSettings(for: scope),
              case .custom(let path) = settings.shell else { return nil }
        let expandedPath = NSString(string: path).expandingTildeInPath
        guard !FileManager.default.isExecutableFile(atPath: expandedPath) else { return nil }
        return "The custom shell is unavailable or not executable. New terminals will use your login shell."
    }

    private func repairScope() {
        switch scope {
        case .global:
            break
        case .folder(let folderID):
            if !model.folders.contains(where: { $0.id == folderID }) {
                model.prepareSettings(for: .global)
            }
        case .workspace(let workspaceID):
            if !model.workspaces.contains(where: { $0.id == workspaceID }) {
                model.prepareSettings(for: .global)
            }
        }
    }
}

struct SettingsFieldOutline: ViewModifier {
    func body(content: Content) -> some View {
        content.overlay {
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(Theme.textTertiary)
                .allowsHitTesting(false)
        }
    }
}

private struct FilePatternsEditor: View {
    @Binding private var patterns: [String]
    @State private var draft: String
    @FocusState private var isEditing: Bool
    private let accessibilityLabel: String
    private let height: CGFloat

    init(
        patterns: Binding<[String]>,
        accessibilityLabel: String = "Patterns for files opened as text",
        height: CGFloat = 110
    ) {
        _patterns = patterns
        _draft = State(initialValue: patterns.wrappedValue.joined(separator: "\n"))
        self.accessibilityLabel = accessibilityLabel
        self.height = height
    }

    var body: some View {
        TextEditor(text: $draft)
            .font(.system(.body, design: .monospaced))
            .multilineTextAlignment(.leading)
            .frame(width: 260, height: height)
            .overlay {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(isEditing ? Theme.accent : Theme.textTertiary)
                    .allowsHitTesting(false)
            }
            .accessibilityLabel(accessibilityLabel)
            .focused($isEditing)
            .onChange(of: draft) { _, newValue in
                let updatedPatterns = newValue.components(separatedBy: .newlines)
                if updatedPatterns != patterns {
                    patterns = updatedPatterns
                }
            }
            .onChange(of: patterns) { _, newValue in
                guard !isEditing else { return }
                draft = newValue.joined(separator: "\n")
            }
            .onChange(of: isEditing) { _, editing in
                if !editing {
                    draft = patterns.joined(separator: "\n")
                }
            }
    }
}

private struct NewPaneContentControl: View {
    let title: String
    let value: Binding<NewPaneContent>
    let offersConversation: Bool

    var body: some View {
        Picker(title, selection: value) {
            ForEach(NewPaneContent.options(offersConversation: offersConversation)) { option in
                Text(label(for: option.content))
                    .tag(option.content)
                    .selectionDisabled(!option.isEnabled)
            }
        }
        .labelsHidden()
        .fixedSize()
    }

    private func label(for content: NewPaneContent) -> String {
        switch content {
        case .terminal: "Terminal"
        case .browser: "Browser"
        case .conversation: "Conversation"
        }
    }
}

/// The model, reasoning and permissions one agent's new conversations start with, listing what the
/// server says the agent offers.
private struct ConversationDefaultsRows: View {
    let model: AppModel
    let scope: TerminalSettingsScope
    let agent: ConversationAgent

    @State private var loaded: ConversationOptionsResult?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("\(ConversationWording.agentName(agent)) defaults")
                .font(Theme.Font.ui(13, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            // Only a setup script names profiles, and only for folders it knows.
            if loaded?.profiles.isEmpty == false || !storedValue(.profile).isEmpty {
                row("Profile", field: .profile, offered: loaded?.profiles)
            }
            row("Model", field: .model, offered: loaded?.models)
            row("Reasoning", field: .reasoning,
                offered: loaded?.reasonings.map { ConversationChoice(id: $0, label: $0) })
            row("Permissions", field: .permissions,
                offered: loaded?.offeredPermissions.map {
                    ConversationChoice(id: $0.value, label: ConversationWording.permissionsName($0))
                })
            if let problem {
                Text(problem)
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        // The server's answer changes with the folder, the script and the full access marker.
        .task(id: "\(agent.value)/\(scope)/\(model.store.globalSettings.conversationSetupScript)/\(model.store.globalSettings.allowsFullConversationAccess)") { await load() }
    }

    /// A nil list is one still to come: the picker shows the stored value and cannot be changed.
    private func row(
        _ title: String, field: ConversationDefaultField, offered: [ConversationChoice]?
    ) -> some View {
        let selected = storedValue(field)
        let caption = field == .permissions && !selected.isEmpty
            ? ConversationWording.permissionsCaption(ConversationPermissions(selected), agent: agent)
            : nil
        return ScopedSettingRow(
            model: model,
            scope: scope,
            title: title,
            caption: caption,
            global: \TerminalPreferences.[conversation: field, agent: agent],
            override: \TerminalPreferencesOverrides.[conversation: field, agent: agent]
        ) { value in
            Picker(title, selection: value) {
                // No profile is the agent's own standard login.
                Text(field == .profile ? "Default" : "Agent's default").tag("")
                // One Text per item, and the divider outside any ForEach: the closed popup button
                // draws nothing for an item that shares its ForEach element with another view.
                let fullAccess = (offered ?? []).filter {
                    field == .permissions && ConversationPermissions($0.id) == .full
                }
                ForEach((offered ?? []).filter { choice in !fullAccess.contains { $0.id == choice.id } }) { choice in
                    Text(choice.label).tag(choice.id)
                }
                if !fullAccess.isEmpty { Divider() }
                ForEach(fullAccess) { choice in
                    Text(choice.label).tag(choice.id)
                }
                let stored = value.wrappedValue
                if !stored.isEmpty, offered?.contains(where: { $0.id == stored }) != true {
                    Text(offered == nil ? stored : missingLabel(stored, field: field)).tag(stored)
                }
            }
            .labelsHidden()
            .fixedSize()
            .disabled(offered == nil)
        }
        .id("\(agent.value)/\(field.rawValue)")
    }

    private func storedValue(_ field: ConversationDefaultField) -> String {
        model.resolvedSettings(for: scope)?[conversation: field, agent: agent] ?? ""
    }

    private func missingLabel(_ stored: String, field: ConversationDefaultField) -> String {
        if field == .profile { return "\(stored) (not offered here)" }
        return field == .permissions && ConversationPermissions(stored) == .full
            ? "\(ConversationWording.permissionsName(.full)) (turned off on this server)"
            : "\(stored) (not offered now)"
    }

    private func load() async {
        loaded = nil
        problem = nil
        let name = ConversationWording.agentName(agent)
        do {
            let options = try await model.conversationOptions(for: agent, scope: scope)
            guard !Task.isCancelled else { return }
            if let info = options.agents.first(where: { $0.agent == agent }), !info.available {
                problem = "\(name) isn't ready on this Mac\(info.problem.map { ": \($0)" } ?? ".")"
            } else {
                loaded = options
            }
        } catch is CancellationError {
        } catch {
            problem = "Can't list \(name)'s choices: \(error.localizedDescription)"
        }
    }
}

private struct ConversationSetupScriptField: View {
    let model: AppModel
    @State private var draft = SetupScriptDraft()
    @FocusState private var isEditing: Bool

    private var saved: String { model.store.globalSettings.conversationSetupScript }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Session setup script").font(Theme.Font.ui(13, weight: .medium))
            HStack(spacing: 8) {
                TextField("Session setup script", text: $draft.text, prompt: Text("Path to a script, or empty for none"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity)
                    .help(draft.text)
                    .focused($isEditing)
                    .onSubmit { draft.commit() }
                Button {
                    draft.text = ""
                    draft.commit()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary)
                .disabled(draft.text.isEmpty)
                .help("Clear the setup script")
                .accessibilityLabel("Clear the setup script")
                Button("Choose…") { Task { await choose() } }
            }
            // The server these conversations run on is this Mac, so its files can be checked here.
            if let problem = ConversationServerFiles.setupScriptProblem(saved) {
                Text(problem.message)
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(problem.message)
            }
        }
        .onAppear { draft.attach(to: model) }
        .onChange(of: isEditing) { _, editing in
            if !editing { draft.commit() }
        }
        .onDisappear { draft.commit() }
        // Closing the Settings window does not always make its views disappear.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
            draft.commit()
        }
    }

    private func choose() async {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        let current = (saved as NSString).expandingTildeInPath as NSString
        panel.directoryURL = URL(
            fileURLWithPath: saved.isEmpty ? NSHomeDirectory() : current.deletingLastPathComponent,
            isDirectory: true)
        guard await panel.begin() == .OK, let path = panel.url?.path else { return }
        draft.text = path
        draft.commit()
    }
}

/// A switch for a setting that only exists globally, laid out like a scoped row without the
/// inherit and override line.
private struct GlobalSettingRow: View {
    @Bindable var model: AppModel
    let title: String
    var caption: String?
    let setting: WritableKeyPath<TerminalPreferences, Bool>

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(Theme.Font.ui(13, weight: .medium))
                if let caption {
                    Text(caption)
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: Binding(
                get: { model.store.globalSettings[keyPath: setting] },
                set: { value in model.updateGlobalSettings { $0[keyPath: setting] = value } }
            ))
            .labelsHidden()
        }
    }
}

private struct ScopedSettingRow<Value, Control: View>: View {
    @Bindable var model: AppModel
    let scope: TerminalSettingsScope
    let title: String
    let caption: String?
    let globalKeyPath: WritableKeyPath<TerminalPreferences, Value>
    let overrideKeyPath: WritableKeyPath<TerminalPreferencesOverrides, Value?>
    let control: (Binding<Value>) -> Control

    init(
        model: AppModel,
        scope: TerminalSettingsScope,
        title: String,
        caption: String? = nil,
        global: WritableKeyPath<TerminalPreferences, Value>,
        override: WritableKeyPath<TerminalPreferencesOverrides, Value?>,
        @ViewBuilder control: @escaping (Binding<Value>) -> Control
    ) {
        self.model = model
        self.scope = scope
        self.title = title
        self.caption = caption
        globalKeyPath = global
        overrideKeyPath = override
        self.control = control
    }

    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(Theme.Font.ui(13, weight: .medium))
                if let caption {
                    Text(caption)
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if scope != .global {
                    HStack(spacing: 0) {
                        Text("\(hasOverride ? "Overrides" : "Inherited from") \(inheritanceSource) · ")
                        Button(hasOverride ? "Reset" : "Override") {
                            overrideBinding.wrappedValue = !hasOverride
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.accent)
                        .accessibilityLabel("\(hasOverride ? "Reset" : "Override") \(title)")
                    }
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(hasOverride ? Theme.accent : Theme.textSecondary)
                }
            }
            Spacer(minLength: 8)
            control(valueBinding)
                .disabled(!isEditable)
                .opacity(isEditable ? 1 : 0.45)
        }
    }

    private var resolvedValue: Value {
        model.resolvedSettings(for: scope)?[keyPath: globalKeyPath]
            ?? TerminalPreferences.default[keyPath: globalKeyPath]
    }

    private var hasOverride: Bool {
        guard scope != .global else { return true }
        return model.settingsOverrides(for: scope)?[keyPath: overrideKeyPath] != nil
    }

    private var isEditable: Bool {
        scope == .global || hasOverride
    }

    private var valueBinding: Binding<Value> {
        Binding(
            get: { resolvedValue },
            set: { value in
                model.setSetting(
                    value,
                    at: scope,
                    global: globalKeyPath,
                    override: overrideKeyPath
                )
            }
        )
    }

    private var overrideBinding: Binding<Bool> {
        Binding(
            get: { hasOverride },
            set: { shouldOverride in
                if shouldOverride {
                    model.setSetting(
                        resolvedValue,
                        at: scope,
                        global: globalKeyPath,
                        override: overrideKeyPath
                    )
                } else {
                    model.clearSettingOverride(at: scope, overrideKeyPath)
                }
            }
        )
    }

    private var inheritanceSource: String {
        switch scope {
        case .global:
            return "Global"
        case .folder:
            return "Global"
        case .workspace(let workspaceID):
            guard let workspace = model.workspaces.first(where: { $0.id == workspaceID }),
                  let folderID = workspace.folderID,
                  let folder = model.folders.first(where: { $0.id == folderID }),
                  folder.settingsOverrides?[keyPath: overrideKeyPath] != nil else {
                return "Global"
            }
            return folder.title
        }
    }
}

private struct ShellSettingControl: View {
    @Binding var value: TerminalShell

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Picker("Shell", selection: kindBinding) {
                Text("Login shell").tag(ShellKind.login)
                Text("Custom").tag(ShellKind.custom)
            }
            .labelsHidden()
            .frame(width: 180)

            if case .custom = value {
                TextField("Shell path", text: pathBinding)
                    .frame(width: 260)
                    .accessibilityLabel("Custom shell path")
            }
        }
    }

    private var kindBinding: Binding<ShellKind> {
        Binding(
            get: {
                if case .custom = value { return .custom }
                return .login
            },
            set: { kind in
                switch kind {
                case .login:
                    value = .loginShell
                case .custom:
                    value = .custom(path: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
                }
            }
        )
    }

    private var pathBinding: Binding<String> {
        Binding(
            get: {
                guard case .custom(let path) = value else { return "" }
                return path
            },
            set: { value = .custom(path: $0) }
        )
    }

    private enum ShellKind: Hashable {
        case login
        case custom
    }
}

private struct WorkingDirectorySettingControl: View {
    @Binding var value: NewSessionWorkingDirectoryPolicy

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            Picker("Working directory", selection: kindBinding) {
                Text("Home").tag(DirectoryKind.home)
                Text("Active pane").tag(DirectoryKind.activePane)
                Text("Custom").tag(DirectoryKind.custom)
            }
            .labelsHidden()
            .frame(width: 180)

            if case .custom = value {
                HStack(spacing: 6) {
                    TextField("Folder", text: pathBinding)
                        .frame(width: 210)
                        .accessibilityLabel("Custom working directory")

                    Button("Choose…", action: chooseDirectory)
                }
            }
        }
    }

    private var kindBinding: Binding<DirectoryKind> {
        Binding(
            get: {
                switch value {
                case .home: return .home
                case .activePane: return .activePane
                case .custom: return .custom
                }
            },
            set: { kind in
                switch kind {
                case .home:
                    value = .home
                case .activePane:
                    value = .activePane
                case .custom:
                    value = .custom(FileManager.default.homeDirectoryForCurrentUser)
                }
            }
        )
    }

    private var pathBinding: Binding<String> {
        Binding(
            get: {
                guard case .custom(let directory) = value else { return "" }
                return directory.path
            },
            set: { path in
                let expandedPath = (path as NSString).expandingTildeInPath
                value = .custom(URL(fileURLWithPath: expandedPath, isDirectory: true).standardizedFileURL)
            }
        )
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if case .custom(let directory) = value {
            panel.directoryURL = directory
        }
        if panel.runModal() == .OK, let directory = panel.url {
            value = .custom(directory.standardizedFileURL)
        }
    }

    private enum DirectoryKind: Hashable {
        case home
        case activePane
        case custom
    }
}

private enum TerminalFontCatalog {
    private static let availableFontNames: [String] = {
        let defaultName = TerminalPreferences.defaultFontPostScriptName
        let available = NSFontManager.shared.availableFonts.filter { name in
            guard let font = NSFont(name: name, size: 13) else { return false }
            return font.fontDescriptor.symbolicTraits.contains(.monoSpace)
        }
        return [defaultName] + available.filter { $0 != defaultName }.sorted { lhs, rhs in
            displayName(for: lhs).localizedCaseInsensitiveCompare(displayName(for: rhs)) == .orderedAscending
        }
    }()

    static func fontNames(including selectedName: String) -> [String] {
        guard !availableFontNames.contains(selectedName) else { return availableFontNames }
        return [selectedName] + availableFontNames
    }

    static func isAvailable(_ postScriptName: String) -> Bool {
        NSFont(name: postScriptName, size: 13) != nil
    }

    static func supportsPowerlineSymbols(_ postScriptName: String) -> Bool {
        guard let font = NSFont(name: postScriptName, size: 13) else { return false }
        let coreTextFont = CTFontCreateWithName(font.fontName as CFString, font.pointSize, nil)
        var character = UniChar(0xE0A0)
        var glyph = CGGlyph()
        return CTFontGetGlyphsForCharacters(coreTextFont, &character, &glyph, 1) && glyph != 0
    }

    static func previewText(for postScriptName: String) -> String {
        let base = "Aa 0O 1l  →  ✓"
        return supportsPowerlineSymbols(postScriptName) ? "\(base)  " : base
    }

    static func displayName(for postScriptName: String) -> String {
        if postScriptName == TerminalPreferences.defaultFontPostScriptName {
            return "Default — GeistMono Nerd Font"
        }
        return NSFont(name: postScriptName, size: 13)?.displayName ?? "\(postScriptName) — unavailable"
    }
}

private extension MyTermCore.TerminalAppearance {
    var settingsLabel: String {
        switch self {
        case .system: return "Follow System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
}

private extension TerminalTheme {
    var settingsLabel: String {
        switch self {
        case .system: return "System"
        case .basic: return "Basic"
        case .solarizedLight: return "Solarized Light"
        case .solarizedDark: return "Solarized Dark"
        }
    }
}

/// The cursor shapes as small terminal previews, so the choice can be seen without leaving Settings.
private struct CursorShapePicker: View {
    @Binding var selection: MyTermCore.TerminalCursorShape
    let fontName: String
    let blinks: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 8) {
            ForEach(MyTermCore.TerminalCursorShape.allCases, id: \.self) { shape in
                Button { selection = shape } label: {
                    VStack(spacing: 6) {
                        preview(for: shape)
                        Text(shape.settingsLabel)
                            .font(Theme.Font.ui(11.5, weight: selection == shape ? .semibold : .regular))
                            .foregroundStyle(selection == shape ? Theme.textStrong : Theme.textSecondary)
                    }
                    .padding(8)
                    .frame(width: 92)
                    .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(selection == shape ? Theme.accent : Theme.hairline, lineWidth: selection == shape ? 1.5 : 1)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(shape.settingsLabel) cursor")
                .accessibilityAddTraits(selection == shape ? .isSelected : [])
            }
        }
    }

    private func preview(for shape: MyTermCore.TerminalCursorShape) -> some View {
        // Keep each shape identifiable while showing the blink cadence.
        TimelineView(.periodic(from: .now, by: 0.53)) { context in
            let animates = blinks && !reduceMotion && isEnabled
            let visible = !animates || Int(context.date.timeIntervalSinceReferenceDate / 0.53).isMultiple(of: 2)
            HStack(spacing: 0) {
                Text("~ % ")
                    .foregroundStyle(Theme.textSecondary)
                cursor(shape)
                    .opacity(visible ? 1 : 0.56)
            }
            .font(.custom(fontName, size: 13))
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .padding(.horizontal, 8)
            .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func cursor(_ shape: MyTermCore.TerminalCursorShape) -> some View {
        switch shape {
        case .block:
            Rectangle().fill(Theme.textPrimary).frame(width: 8, height: 16)
        case .beam:
            Rectangle().fill(Theme.textPrimary).frame(width: 2, height: 16)
                .frame(width: 8, alignment: .leading)
        case .underline:
            Rectangle().fill(Theme.textPrimary).frame(width: 8, height: 2)
                .frame(height: 16, alignment: .bottom)
        }
    }
}

private extension MyTermCore.TerminalCursorShape {
    var settingsLabel: String {
        switch self {
        case .block: return "Block"
        case .beam: return "Beam"
        case .underline: return "Underline"
        }
    }
}

private extension TerminalLineEditingMode {
    var settingsLabel: String {
        switch self {
        case .emacs: return "Emacs"
        case .vi: return "Vi"
        }
    }
}

// Flatten conditional content so each visible row gets the same inset and separator.
@MainActor
@resultBuilder
struct SettingsRowsBuilder {
    static func buildExpression<V: View>(_ view: V) -> [AnyView] { [AnyView(view)] }
    static func buildBlock(_ parts: [AnyView]...) -> [AnyView] { parts.flatMap { $0 } }
    static func buildOptional(_ part: [AnyView]?) -> [AnyView] { part ?? [] }
    static func buildEither(first: [AnyView]) -> [AnyView] { first }
    static func buildEither(second: [AnyView]) -> [AnyView] { second }
    static func buildArray(_ parts: [[AnyView]]) -> [AnyView] { parts.flatMap { $0 } }
}

/// A plain button that is clickable across its whole shape, not just where text is drawn, and
/// shows a hover fill so an unselected row still reads as something to click.
private struct SettingsSelectableButtonStyle: ButtonStyle {
    let isSelected: Bool
    let cornerRadius: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        SelectableLabel(configuration: configuration, isSelected: isSelected, cornerRadius: cornerRadius)
    }

    private struct SelectableLabel: View {
        let configuration: Configuration
        let isSelected: Bool
        let cornerRadius: CGFloat
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .background(fill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .onHover { isHovering = $0 }
        }

        private var fill: Color {
            if isSelected || configuration.isPressed { return Theme.selectedFill }
            return isHovering ? Theme.hoverFill : .clear
        }
    }
}

private extension SettingsView {
    static func title(for label: ClaudeAccountLabel) -> String {
        switch label {
        case .organization: "Organization"
        case .profile: "Profile name"
        }
    }
}

struct SettingsCard: View {
    /// The leading and trailing padding of each row, shared by the title and the separators.
    static let rowInset: CGFloat = 14

    let title: String
    let dimmed: Bool
    let rows: [AnyView]
    let insetRows: Bool

    @Environment(\.settingsHighlightedCard) private var highlightedCard

    init(_ title: String, dimmed: Bool = false, insetRows: Bool = true, @SettingsRowsBuilder content: () -> [AnyView]) {
        self.title = title
        self.dimmed = dimmed
        self.insetRows = insetRows
        rows = content()
    }

    private var isHighlighted: Bool { highlightedCard == title }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(Theme.Font.ui(13, weight: .semibold))
                .foregroundStyle(Theme.textStrong)
                .padding(.horizontal, Self.rowInset)
            VStack(spacing: 0) {
                ForEach(rows.indices, id: \.self) { index in
                    if index > 0 { SettingsRowDivider() }
                    rows[index]
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, insetRows ? 11 : 0)
                        .padding(.horizontal, insetRows ? Self.rowInset : 0)
                }
            }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isHighlighted ? Theme.accent : Theme.hairline, lineWidth: isHighlighted ? 2 : 1)
            }
            .shadow(color: isHighlighted ? Theme.accent.opacity(0.25) : .clear, radius: 8)
        }
        .opacity(dimmed ? 0.5 : 1)
        .id(title)
    }
}
