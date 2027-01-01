import AppKit
import Foundation
import MyTermCore
import MyTermPlatform
import MyTermUI
import Observation

enum ConversationSettingError: LocalizedError {
    case noServer
    case noAnswer

    var errorDescription: String? {
        switch self {
        case .noServer:
            "Conversations run on the MyTerm server, which this build does not use."
        case .noAnswer:
            "The MyTerm server did not start conversations in time. Try again. If it keeps happening, "
                + "update the server. Your terminals keep running either way."
        }
    }
}

extension AppModel {
    /// Whether the ways to start a new conversation are shown. Existing panes work either way.
    var offersConversations: Bool {
        _ = stateVersion
        return store.globalSettings.usesConversations
    }

    private var conversationTabs: [(workspaceID: WorkspaceID, groupID: TabGroupID, tab: Tab,
                                    pane: ConversationPaneSession)] {
        store.workspaces.flatMap { workspace in
            workspace.orderedGroups.flatMap { group in
                group.tabs.compactMap { tab in
                    tab.conversationSession.map { (workspace.id, group.id, tab, $0) }
                }
            }
        }
    }

    func conversationLocations(_ conversationID: String)
        -> [(workspaceID: WorkspaceID, groupID: TabGroupID, tab: Tab, pane: ConversationPaneSession)] {
        conversationTabs.filter { $0.pane.conversationID == conversationID }
    }

    /// Those on this Mac's own server, which this Mac starts and writes the settings of.
    private var localConversationTabs: [(workspaceID: WorkspaceID, groupID: TabGroupID, tab: Tab,
                                         pane: ConversationPaneSession)] {
        conversationTabs.filter { otherServerID($0.tab.serverID) == nil }
    }

    private func conversationTab(_ paneID: PaneID)
        -> (workspaceID: WorkspaceID, groupID: TabGroupID, tab: Tab, pane: ConversationPaneSession)? {
        conversationTabs.first { $0.pane.paneID == paneID }
    }

    // MARK: - Server

    /// Saved conversation panes need the server's host whether or not new ones are offered. The
    /// server's runtime files do not survive a restart of the Mac, so they are written each launch.
    func startConversationsIfNeeded() {
        // Whether or not conversations start: a marker this Mac no longer wants must not stay.
        applyFullAccessSetting()
        guard store.globalSettings.usesConversations || !localConversationTabs.isEmpty
                || conversations.memory.hasUsedConversations else {
            do { try conversations.server?.files.forgetDurableEnablement() } catch {
                errorDescription = "Could not turn conversations off for the server's next start: \(error.localizedDescription)"
            }
            return
        }
        // Started here even with no server, so a saved pane's first render has nothing to create.
        conversations.start()
        observeConversationSummaries()
        guard conversations.isAvailable else { return }
        conversationStartup = Task { [weak self] in
            guard let self else { return }
            do {
                try await conversations.prepareServer(setupScript: store.globalSettings.conversationSetupScript)
                let answered = await conversations.waitForHost()
                followSavedConversations()
                if answered { await recordWhetherServerHasConversations() }
            } catch {
                errorDescription = "Conversations could not start: \(error.localizedDescription)"
            }
        }
    }

    func setAllowsFullConversationAccess(_ isAllowed: Bool) {
        updateGlobalSettings { $0.allowsFullConversationAccess = isAllowed }
        applyFullAccessSetting()
        allConversationCoordinators.forEach { $0.refreshOptions() }
    }

    func setApprovesAllInFullAccess(_ isOn: Bool) {
        updateGlobalSettings { $0.approvesAllInFullAccess = isOn }
        applyFullAccessSetting()
    }

    func setUnifiesSkillTrigger(_ isOn: Bool) {
        updateGlobalSettings { $0.unifiesSkillTrigger = isOn }
        allConversationCoordinators.forEach { $0.setUnifiedSkillTrigger(isOn) }
    }

    func setUsesConversationReadingWidth(_ isOn: Bool) {
        updateGlobalSettings { $0.usesConversationReadingWidth = isOn }
        allConversationCoordinators.forEach { $0.setUsesReadingWidth(isOn) }
    }

    /// Window layout rather than a setting, so it stays in this device's defaults.
    static let artifactsWidthKey = "conversationArtifactsWidth"

    private func applyFullAccessSetting() {
        guard let server = conversations.server, !conversations.usesFixture else { return }
        do {
            let settings = store.globalSettings
            try server.files.setFullAccess(settings.allowsFullConversationAccess,
                                           approvesAll: settings.approvesAllInFullAccess)
        } catch {
            errorDescription = "Could not change full access for conversations: \(error.localizedDescription)"
        }
    }

    /// Turning it on keeps the setting only once the server's conversation host has answered.
    func setUsesConversations(_ isOn: Bool) async {
        guard !conversations.isEnabling else { return }
        guard isOn else {
            do { try conversations.server?.files.recordTurnedOff(true) } catch {
                errorDescription = "Conversations are off here, but the server was not told: \(error.localizedDescription)"
            }
            updateGlobalSettings { $0.usesConversations = false }
            conversations.refreshOptions()
            await recordWhetherServerHasConversations()
            return
        }
        guard conversations.isAvailable else {
            errorDescription = ConversationSettingError.noServer.localizedDescription
            return
        }
        conversations.isEnabling = true
        defer { conversations.isEnabling = false }
        let wasEnabled = conversations.server?.files.isEnabled == true
        do {
            conversations.start()
            observeConversationSummaries()
            try conversations.server?.files.recordTurnedOff(false)
            try await conversations.prepareServer(setupScript: store.globalSettings.conversationSetupScript)
            guard await conversations.waitForHost() else { throw ConversationSettingError.noAnswer }
            conversations.recordUsed()
            updateGlobalSettings { $0.usesConversations = true }
            conversations.refreshOptions()
        } catch {
            errorDescription = error.localizedDescription
            if !wasEnabled, localConversationTabs.isEmpty, !conversations.memory.hasUsedConversations {
                do { try conversations.server?.files.disable() } catch { errorDescription = error.localizedDescription }
                conversations.stop()
            }
        }
    }

    /// Turning the setting off never removes the marker. A list taken here can be cut short or
    /// overtaken by a new conversation, and removing it on that evidence could leave one with no
    /// host to restart. The marker goes with the next restart of the Mac, and is only written
    /// again while something still needs it.
    private func recordWhetherServerHasConversations() async {
        guard let session = conversations.session else { return }
        do {
            let summaries = try await session.list()
            // A cut-off list may be hiding one that is not archived.
            if session.conversationsTruncated || !summaries.allSatisfy(\.archived) {
                conversations.recordUsed()
            }
        } catch {
            // Unknown counts as yes, which costs an idle process at most.
            conversations.recordUsed()
            ConversationCoordinator.log("Could not list conversations: \(error.localizedDescription)")
        }
    }

    /// An agent can ask for a page before its pane has ever been on screen, so saved panes follow
    /// their conversations from launch.
    private func followSavedConversations() {
        follow(localConversationTabs)
    }

    /// The same for other servers, once the account says where they are.
    func followRemoteConversations() {
        follow(conversationTabs.filter {
            otherServerID($0.tab.serverID) != nil && isConversationServerKnown($0.tab.serverID)
                && conversationCoordinator(forServer: $0.tab.serverID).model(for: $0.pane.paneID) == nil
        })
    }

    private func follow(_ locations: [(workspaceID: WorkspaceID, groupID: TabGroupID, tab: Tab,
                                       pane: ConversationPaneSession)]) {
        for location in locations where location.pane.conversationID != nil {
            let model = conversationViewModel(for: location.pane, workspaceID: location.workspaceID)
            Task { await model.activate() }
        }
    }

    func setConversationSetupScript(_ path: String) {
        do {
            _ = try ConversationServerFiles.absoluteSetupScript(path)
        } catch {
            errorDescription = error.localizedDescription
            return
        }
        updateGlobalSettings { $0.conversationSetupScript = path }
        guard let server = conversations.server, server.files.isEnabled else { return }
        do {
            try server.files.writeSetupScript(store.globalSettings.conversationSetupScript)
        } catch {
            errorDescription = "The setup script setting could not be saved for the server: \(error.localizedDescription)"
        }
        conversations.refreshOptions()
    }

    // MARK: - New panes

    /// The content a new workspace or pane takes. nil means a terminal, which is also what a
    /// conversation choice gives while conversations are off.
    func newPaneTabContent(
        _ kind: NewPaneContent,
        settings: TerminalPreferences,
        workspace: Workspace,
        directory: URL,
        conversationBaseFolder: () throws -> URL
    ) throws -> TabContent? {
        switch kind {
        case .terminal:
            return nil
        case .browser:
            guard let url = Self.browserStartPage else { throw AppModelError.defaultBrowserURLInvalid }
            return .browser(BrowserSession(url: url, profile: browserDataProfileResolver.resolve(
                scope: settings.browserDataScope, workspace: workspace, sourceWorkingDirectory: directory)))
        case .conversation:
            return try newConversationContent(
                settings: settings, workspaceID: workspace.id, baseFolder: conversationBaseFolder)
        }
    }

    func newConversationContent(
        settings: TerminalPreferences,
        workspaceID: WorkspaceID,
        baseFolder: () throws -> URL
    ) throws -> TabContent? {
        guard store.globalSettings.usesConversations, conversations.isAvailable else { return nil }
        conversations.start()
        observeConversationSummaries()
        return conversationContent(
            on: conversations, settings: settings, workspaceID: workspaceID, folder: try baseFolder().path)
    }

    /// An empty folder is one the pane still has to ask its server for.
    func conversationContent(
        on coordinator: ConversationCoordinator, settings: TerminalPreferences,
        workspaceID: WorkspaceID, folder: String
    ) -> TabContent {
        // The agent the pane will open with, so its tab shows the right one from the start.
        let remembered = coordinator.memory.choices(
            forFolder: coordinator.memory.lastProject(for: workspaceID) ?? folder)
        return .conversation(ConversationPaneSession(
            agent: remembered?.agent ?? settings.defaultConversationAgent, baseFolder: folder))
    }

    /// What was last used in a folder. Settings choose the agent where nothing was.
    private func rememberedConversationChoices(
        forFolder folder: String, workspaceID: WorkspaceID, on coordinator: ConversationCoordinator
    ) -> ConversationPicks {
        var choices = coordinator.memory.choices(forFolder: folder) ?? ConversationPicks()
        if choices.agent == nil {
            choices.agent = resolvedSettings(for: .workspace(workspaceID))?.defaultConversationAgent
        }
        return choices
    }

    func createConversationTab(in tabGroupID: TabGroupID? = nil, on target: ServerTarget = .focused) {
        guard offersConversations else { return }
        if let serverID = resolveServer(target, in: tabGroupID) {
            open(.conversation, onOtherServer: serverID,
                 at: .tab(store.selectedWorkspaceID, tabGroupID ?? selectedWorkspace.focusedTabGroupID))
            return
        }
        perform {
            let workspaceID = store.selectedWorkspaceID
            let workspace = selectedWorkspace
            let groupID = tabGroupID ?? workspace.focusedTabGroupID
            let settings = try store.resolvedSettings(for: workspaceID)
            let source = workspace.group(id: groupID)?.selectedTab
            guard let content = try newConversationContent(settings: settings, workspaceID: workspaceID, baseFolder: {
                try conversationBaseFolder(from: source, in: workspaceID)
            }) else {
                throw ConversationSettingError.noServer
            }
            try addConversation(content, to: workspaceID, groupID: groupID)
        }
    }

    func conversationBaseFolder(from source: Tab?, in workspaceID: WorkspaceID) throws -> URL {
        // A folder of another server means nothing to this one.
        let source = otherServerID(source?.serverID) == nil ? source : nil
        if let conversation = source?.conversationSession {
            return URL(fileURLWithPath: conversation.baseFolder, isDirectory: true)
        }
        return try newSessionWorkingDirectory(
            for: workspaceID, activePaneFallback: source?.terminalSession?.workingDirectory)
    }

    private func addConversation(_ content: TabContent, to workspaceID: WorkspaceID, groupID: TabGroupID,
                                 serverID: String? = nil) throws {
        let tabID = try store.addTab(to: workspaceID, tabGroupID: groupID, content: content, serverID: serverID)
        restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: groupID)
        if let tab = store.workspaces.first(where: { $0.id == workspaceID })?.tab(id: tabID) {
            focusContent(of: tab)
        }
    }

    /// Shows a conversation that already exists on the server, where it is already open or in a
    /// new tab. `emptyPaneID` is the unused new-conversation pane it was picked from.
    func openExistingConversation(
        _ summary: ConversationSummary,
        from emptyPaneID: PaneID? = nil,
        on serverID: String? = nil
    ) {
        let source = emptyPaneID.flatMap(conversationTab)
        let serverID = otherServerID(source?.tab.serverID ?? serverID)
        let coordinator = conversationCoordinator(forServer: serverID)
        if let existing = conversationTabs.first(where: {
            $0.pane.conversationID == summary.id && otherServerID($0.tab.serverID) == serverID
        }) {
            revealTab(existing.tab.id, in: existing.workspaceID)
        } else {
            perform {
                coordinator.start()
                if serverID == nil { observeConversationSummaries() }
                let workspaceID = source?.workspaceID ?? store.selectedWorkspaceID
                let groupID = source?.groupID
                    ?? store.workspaces.first(where: { $0.id == workspaceID })?.focusedTabGroupID
                guard let groupID else { throw AppModelError.workspaceUnavailable(workspaceID) }
                try addConversation(.conversation(ConversationPaneSession(
                    conversationID: summary.id, agent: summary.agent, baseFolder: summary.baseFolder,
                    folder: summary.folder, title: summary.title)), to: workspaceID, groupID: groupID,
                    serverID: serverID)
            }
        }
        coordinator.recordUsed()
        guard let source, source.pane.conversationID == nil,
              coordinator.model(for: source.pane.paneID)?.draft.isEmpty != false,
              // A message being sent or held has left the draft, and the pane is still its only home.
              coordinator.model(for: source.pane.paneID)?.isSending != true,
              store.workspaces.first(where: { $0.id == source.workspaceID })?.tab(id: source.tab.id) != nil,
              conversationTabs.contains(where: { $0.pane.conversationID == summary.id }) else { return }
        perform {
            _ = try store.closeTab(workspaceID: source.workspaceID, tabGroupID: source.groupID, tabID: source.tab.id)
            releaseConversationPane(source.pane.paneID)
        }
    }

    // MARK: - Panes

    func conversationViewModel(
        for pane: ConversationPaneSession,
        workspaceID: WorkspaceID
    ) -> ConversationViewModel {
        let paneID = pane.paneID
        let serverID = conversationServerID(ofPane: paneID)
        let conversations = conversationCoordinator(forServer: serverID)
        // A paired Companion can bind a tab while this pane already has a model for it.
        if let model = conversations.model(for: pane.paneID),
           pane.conversationID == nil || model.conversationID == pane.conversationID || model.isSending {
            return model
        }
        let replaced = conversations.model(for: pane.paneID)
        if replaced != nil { conversations.release(pane.paneID) }
        let model = ConversationViewModel(
            session: conversations.start(),
            conversationID: pane.conversationID,
            baseFolder: pane.baseFolder,
            serverName: serverID.map { remotePanes.name(of: $0) } ?? "this Mac",
            picks: ConversationPicks(project: conversations.memory.lastProject(for: workspaceID)),
            usedFolders: conversations.memory.usedFolders(for: workspaceID),
            rememberedChoices: { [weak self] folder in
                guard let self else { return ConversationPicks() }
                return self.rememberedConversationChoices(
                    forFolder: folder, workspaceID: self.conversationTab(paneID)?.workspaceID ?? workspaceID,
                    on: conversations)
            },
            openURL: { [weak self] url, fromAgent in
                self?.openConversationURL(url, fromAgent: fromAgent, paneID: paneID)
            },
            pickFolderElsewhere: { [weak self] in
                guard serverID != nil else { return await self?.pickConversationFolder() }
                return await self?.pickServerFolder(paneID: paneID)
            })
        model.autoOpensAgentPages = true
        model.unifiedSkillTrigger = store.globalSettings.unifiesSkillTrigger
        model.usesReadingWidth = store.globalSettings.usesConversationReadingWidth
        if let width = UserDefaults.standard.object(forKey: Self.artifactsWidthKey) as? Double {
            model.artifactsWidth = width
        }
        model.onArtifactsWidthChanged = { UserDefaults.standard.set($0, forKey: Self.artifactsWidthKey) }
        model.settingsDefaults = { [weak self] agent in
            guard let self else { return ConversationStartingChoices() }
            let workspaceID = self.conversationTab(paneID)?.workspaceID ?? workspaceID
            return self.resolvedSettings(for: .workspace(workspaceID))?.conversationChoices(for: agent)
                ?? ConversationStartingChoices()
        }
        model.usesSetupScript = { [weak self] in
            // This Mac's setting; another server runs whatever its owner set there.
            serverID == nil && self?.store.globalSettings.conversationSetupScript.isEmpty == false
        }
        model.onConversationCreated = { [weak self] summary, _ in
            self?.conversationWasCreated(summary, paneID: paneID)
        }
        model.onPicksChanged = { [weak self] picks in
            self?.conversationPicksChanged(picks, paneID: paneID)
        }
        model.onProjectChanged = { [weak self] project in
            guard let self, let location = self.conversationTab(paneID) else { return }
            self.perform { try conversations.memory.saveProject(project, for: location.workspaceID) }
        }
        model.onChoicesUsed = { [weak self] folder, picks in
            self?.perform { try conversations.memory.saveChoices(picks, forFolder: folder) }
        }
        model.onOpenExisting = { [weak self] summary in
            self?.openExistingConversation(summary, from: paneID)
        }
        // Every clicked link comes here; openFromConversation decides what macOS may be given.
        model.handlesAnyLink = true
        model.openFile = { [weak self] path in self?.openConversationFile(path, paneID: paneID) }
        model.imageFiles = conversationImageFiles(forServer: serverID)
        model.openTerminal = { [weak self] in self?.openTerminalForConversation(paneID: paneID) }
        model.openTerminalInFolder = { [weak self] folder in
            self?.splitConversationPane(paneID, withTerminalAt: folder)
        }
        conversations.keep(model, for: paneID)
        if let replaced { model.takeDraft(from: replaced) }
        if replaced != nil { Task { await model.activate() } }
        if pane.conversationID == nil, model.picks.agent != pane.agent {
            // Later, because a pane makes its model while SwiftUI is drawing it.
            Task { [weak self, weak model] in
                guard let self, let model, model.conversationID == nil else { return }
                self.conversationPicksChanged(model.picks, paneID: paneID)
            }
        }
        watchAgentPages(of: model, paneID: paneID)
        return model
    }

    /// Moves an open pane over to the conversation its tab was bound to. A message being sent
    /// finishes first: the model holding it is the only place it can come back to.
    func refreshConversationModel(paneID: PaneID) {
        let conversations = conversationCoordinator(forPane: paneID)
        guard let location = conversationTab(paneID), let bound = location.pane.conversationID,
              let model = conversations.model(for: paneID), model.conversationID != bound else { return }
        guard model.isSending else {
            _ = conversationViewModel(for: location.pane, workspaceID: location.workspaceID)
            return
        }
        withObservationTracking {
            _ = model.isSending
        } onChange: { [weak self] in
            Task { @MainActor in self?.refreshConversationModel(paneID: paneID) }
        }
    }

    /// Pages an agent asks for open even while its tab is not the one on screen.
    private func watchAgentPages(of model: ConversationViewModel, paneID: PaneID) {
        withObservationTracking {
            _ = model.openRequestIDs
            _ = model.isLive
        } onChange: { [weak self, weak model] in
            Task { @MainActor in
                guard let self, let model, self.conversationCoordinator(forPane: paneID).model(for: paneID) === model else { return }
                model.syncAgentPages()
                self.watchAgentPages(of: model, paneID: paneID)
            }
        }
    }

    private func conversationWasCreated(_ summary: ConversationSummary, paneID: PaneID) {
        let conversations = conversationCoordinator(forPane: paneID)
        guard let location = conversationTab(paneID) else { return }
        perform {
            try store.updateConversationSession(
                workspaceID: location.workspaceID, tabGroupID: location.groupID, tabID: location.tab.id
            ) {
                $0.conversationID = summary.id
                $0.agent = summary.agent
                $0.folder = summary.folder
                $0.title = summary.title
            }
            try conversations.memory.recordFolder(summary.folder, for: location.workspaceID)
        }
        conversations.recordUsed()
        conversations.model(for: paneID)?.usedFolders = conversations.memory.usedFolders(for: location.workspaceID)
    }

    private func conversationPicksChanged(_ picks: ConversationPicks, paneID: PaneID) {
        guard let location = conversationTab(paneID) else { return }
        guard let agent = picks.agent else { return }
        perform {
            try store.updateConversationSession(
                workspaceID: location.workspaceID, tabGroupID: location.groupID, tabID: location.tab.id
            ) { $0.agent = agent }
        }
    }

    private func openConversationURL(_ url: URL, fromAgent: Bool, paneID: PaneID) {
        guard let location = conversationTab(paneID) else { return }
        if let serverID = otherServerID(location.tab.serverID) {
            openRemoteConversationLink(url, fromAgent: fromAgent, serverID: serverID, location: location)
            return
        }
        openFromConversation(url, fromAgent: fromAgent, workspaceID: location.workspaceID,
                             tabID: location.tab.id, paneID: paneID)
    }

    /// Both a page and a file named by a conversation on another server are that server's.
    private func openRemoteConversationLink(
        _ url: URL, fromAgent: Bool, serverID: String,
        location: (workspaceID: WorkspaceID, groupID: TabGroupID, tab: Tab, pane: ConversationPaneSession)
    ) {
        if ["http", "https"].contains(url.scheme?.lowercased()) {
            openRemoteURL(url, serverID: serverID, workspaceID: location.workspaceID, tabID: location.tab.id,
                          takesFocus: !fromAgent)
        } else if fromAgent {
            return
        } else if url.isFileURL || (url.scheme == nil && !url.path.isEmpty) {
            openConversationFile(url.path(percentEncoded: false), paneID: location.pane.paneID)
        } else if url.scheme?.lowercased() == "mailto" {
            conversationFiles.composeMail(url)
        } else {
            refusedConversationLink = url
        }
    }

    /// A file named in a conversation, routed as one clicked in a terminal is. The name is the
    /// agent's, so what would run by reaching its default application is only shown in Finder.
    func openConversationFile(_ path: String, paneID: PaneID) {
        guard let location = conversationTab(paneID) else { return }
        if let serverID = otherServerID(location.tab.serverID) {
            openRemoteFile(path, relativeTo: location.pane.folder, serverID: serverID,
                           workspaceID: location.workspaceID, tabID: location.tab.id)
            return
        }
        let named = path.hasPrefix("/")
            ? URL(fileURLWithPath: path)
            : URL(fileURLWithPath: location.pane.folder, isDirectory: true).appendingPathComponent(path)
        // A link is judged by what it points to, not by its name.
        let url = named.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            perform { throw AppModelError.fileUnavailable(path) }
            return
        }
        let isBundle = isDirectory.boolValue && Self.launchedKinds.contains(url.pathExtension.lowercased())
        if conversationFiles.wantsReveal() || isBundle {
            conversationFiles.reveal(url)
        } else {
            open(url, in: location.workspaceID, besideTabID: location.tab.id, paneID: paneID, isAgentNamed: true)
        }
    }

    /// Kinds that run or install something when opened, whatever their permissions say.
    private static let launchedKinds: Set<String> = [
        "action", "app", "command", "fileloc", "inetloc", "jar", "mpkg", "pkg", "terminal", "tool", "workflow",
    ]

    static func runsWhenOpened(_ url: URL) -> Bool {
        launchedKinds.contains(url.pathExtension.lowercased())
            || FileManager.default.isExecutableFile(atPath: url.path)
    }

    private func pickConversationFolder() async -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        return await panel.begin() == .OK ? panel.url?.path : nil
    }

    /// A conversation opened with no folder known on its server asks before anything else.
    func chooseFirstConversationFolder(paneID: PaneID) async {
        conversationCoordinator(forPane: paneID).start()
        guard let folder = await pickServerFolder(paneID: paneID) else { return }
        chooseConversationFolder(folder, paneID: paneID)
    }

    private func pickServerFolder(paneID: PaneID) async -> String? {
        let coordinator = conversationCoordinator(forPane: paneID)
        guard let serverID = conversationServerID(ofPane: paneID), let session = coordinator.session,
              let workspaceID = conversationTab(paneID)?.workspaceID else { return nil }
        return await serverFolderPicks.pick(
            paneID: paneID, serverName: remotePanes.name(of: serverID), session: session,
            usedFolders: coordinator.memory.usedFolders(for: workspaceID).map(\.path))
    }

    private func openTerminalForConversation(paneID: PaneID) {
        guard let location = conversationTab(paneID) else { return }
        if let serverID = otherServerID(location.tab.serverID) {
            open(.terminal, onOtherServer: serverID, at: .tab(location.workspaceID, location.groupID),
                 directory: location.pane.folder)
            return
        }
        perform {
            try createTerminalTab(
                workingDirectory: URL(fileURLWithPath: location.pane.folder, isDirectory: true),
                initialCommand: nil,
                workspaceID: location.workspaceID,
                tabGroupID: location.groupID)
        }
    }

    /// What the server offers for an agent in the folder of the settings scope being edited. A
    /// sidebar folder has no directory of its own, so it is asked about as Global is.
    func conversationOptions(
        for agent: ConversationAgent, scope: TerminalSettingsScope = .global
    ) async throws -> ConversationOptionsResult {
        guard await conversations.waitForHost(), let session = conversations.session else {
            throw ConversationSessionError.notConnected
        }
        var folder = NSHomeDirectory()
        if case .workspace(let id) = scope,
           let workspace = store.workspaces.first(where: { $0.id == id }) {
            folder = try conversationBaseFolder(from: workspace.selectedTab, in: id).path
        }
        // Every profile the script knows, so one can be chosen here whatever the folder.
        return try await session.options(agent: agent, baseFolder: folder, allProfiles: true)
    }

    /// The status strip's folder: a terminal beside the conversation, whatever a new pane opens
    /// with otherwise. A folder that is gone is an error, never a terminal somewhere else.
    func splitConversationPane(_ paneID: PaneID, withTerminalAt folder: String) {
        guard let location = conversationTab(paneID) else { return }
        if let serverID = otherServerID(location.tab.serverID) {
            open(.terminal, onOtherServer: serverID,
                 at: .split(location.workspaceID, location.groupID, .right), directory: folder)
            return
        }
        perform {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw AppModelError.folderUnavailable(folder)
            }
            try store.selectTab(
                workspaceID: location.workspaceID, tabGroupID: location.groupID, tabID: location.tab.id)
            try splitTerminal(
                beside: location.groupID, in: location.workspaceID, edge: .right,
                workingDirectory: URL(fileURLWithPath: folder, isDirectory: true))
        }
    }

    private var focusedConversationPane: ConversationPaneSession? {
        _ = stateVersion
        return store.selectedWorkspace.focusedTabGroup?.selectedTab.conversationSession
    }

    /// The one condition for both the menu item and what it does.
    private var browsableConversation: ConversationViewModel? {
        guard let pane = focusedConversationPane else { return nil }
        // Read so the menu asks again once a pane has made its model; the models are not observed.
        let coordinator = conversationCoordinator(forPane: pane.paneID)
        _ = coordinator.modelsGeneration
        guard let model = coordinator.model(for: pane.paneID),
              model.canBrowseCatalogue, model.composerDisabledReason == nil else { return nil }
        return model
    }

    var canBrowseConversationCommands: Bool { browsableConversation != nil }

    /// Find searches the artifacts panel, so there is nothing to find while it is hidden.
    private var searchableConversation: ConversationViewModel? {
        guard let pane = focusedConversationPane else { return nil }
        let coordinator = conversationCoordinator(forPane: pane.paneID)
        _ = coordinator.modelsGeneration
        guard let model = coordinator.model(for: pane.paneID), model.isShowingArtifacts else { return nil }
        return model
    }

    var canFindInFocusedConversation: Bool { searchableConversation != nil }

    func findInFocusedConversation() {
        searchableConversation?.focusArtifactSearch()
    }

    func browseConversationCommands() {
        browsableConversation?.openCatalogueBrowser()
    }

    // MARK: - Labels and state

    /// Keeps each conversation tab's saved label in step with the server's list.
    func observeConversationSummaries() {
        guard let session = conversations.session, observedConversationSession !== session else { return }
        observedConversationSession = session
        trackConversationSummaries(of: session, serverID: nil)
        trackConversationStates(of: session)
        watchForResumeFailures(in: session)
    }

    /// Another server's coordinator, told of once. Its session starts with its first pane.
    func observeConversationSummaries(of coordinator: ConversationCoordinator, serverID: String) {
        guard let session = coordinator.session else { return }
        trackConversationSummaries(of: session, serverID: serverID)
        trackConversationStates(of: session)
        watchForResumeFailures(in: session)
    }

    private func isCurrentConversationSession(_ session: ConversationSession) -> Bool {
        allConversationCoordinators.contains { $0.session === session }
    }

    private func trackConversationSummaries(of session: ConversationSession, serverID: String?) {
        withObservationTracking {
            _ = session.conversations
        } onChange: { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, self.isCurrentConversationSession(session) else { return }
                self.syncConversationTabs(serverID: serverID)
                self.trackConversationSummaries(of: session, serverID: serverID)
            }
        }
    }

    private func trackConversationStates(of session: ConversationSession) {
        withObservationTracking {
            _ = stateVersion
            for location in conversationTabs {
                _ = conversationState(for: location.tab)
            }
        } onChange: { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, self.isCurrentConversationSession(session) else { return }
                self.allConversationCoordinators.forEach { $0.refreshReadConversations() }
                self.forgetRowReadsOfMovedOnConversations()
                self.markConversationsInFrontOfUserRead()
                self.trackConversationStates(of: session)
            }
        }
    }

    private func forgetRowReadsOfMovedOnConversations() {
        for location in conversationTabs where rowAcknowledgedFinishedTabs.contains(location.tab.id) {
            guard let id = location.pane.conversationID,
                  let state = existingCoordinator(forServer: location.tab.serverID)?.state(for: id),
                  state.agentActivity != .finished else { continue }
            rowAcknowledgedFinishedTabs.remove(location.tab.id)
        }
    }

    /// A turn that finishes in the tab being looked at has nothing to announce.
    private func markConversationsInFrontOfUserRead() {
        for location in conversationTabs where isTabInFrontOfUser(
            workspaceID: location.workspaceID, tabGroupID: location.groupID, tabID: location.tab.id) {
            markConversationRead(location.tab)
        }
    }

    func markConversationRead(_ tab: Tab) {
        guard let id = tab.conversationSession?.conversationID else { return }
        existingCoordinator(forServer: tab.serverID)?.markRead(id)
    }

    private func syncConversationTabs(serverID: String?) {
        guard let coordinator = existingCoordinator(forServer: serverID) else { return }
        if coordinator.session?.conversations.contains(where: { !$0.archived }) == true {
            coordinator.recordUsed()
        }
        for location in conversationTabs where otherServerID(location.tab.serverID) == serverID {
            guard let id = location.pane.conversationID, let summary = coordinator.summary(for: id),
                  location.pane.title != summary.title || location.pane.folder != summary.folder
                    || location.pane.agent != summary.agent else { continue }
            perform {
                try store.updateConversationSession(
                    workspaceID: location.workspaceID, tabGroupID: location.groupID, tabID: location.tab.id
                ) {
                    $0.title = summary.title
                    $0.folder = summary.folder
                    $0.agent = summary.agent
                }
            }
        }
    }

    /// What a tab has to announce: nothing for a finished turn already read.
    func conversationState(for tab: Tab) -> ConversationState? {
        tab.conversationSession?.conversationID.flatMap {
            existingCoordinator(forServer: tab.serverID)?.unreadState(for: $0)
        }
    }

    /// The state that would show most urgently, so a workspace row says what needs the person.
    func conversationState(forWorkspace workspaceID: WorkspaceID) -> ConversationState? {
        let states = store.workspaces.first { $0.id == workspaceID }?.allTabs
            .compactMap { tab -> ConversationState? in
                let state = conversationState(for: tab)
                // Opening the workspace reads its finished turns for the row, as with terminals.
                return state?.agentActivity == .finished && rowAcknowledgedFinishedTabs.contains(tab.id)
                    ? nil : state
            } ?? []
        let urgent = AgentActivity.mostUrgent(of: states.compactMap(\.agentActivity))
        return states.first { $0.agentActivity == urgent && urgent != nil }
    }

    /// The agent a workspace row names: the conversation in front, else the terminal's, else any
    /// conversation the workspace holds.
    func rowAgentIdentity(forWorkspace workspaceID: WorkspaceID) -> AgentIdentity? {
        _ = stateVersion
        let workspace = store.workspaces.first { $0.id == workspaceID }
        if let selected = workspace?.selectedTab?.conversationSession {
            return selected.agent.agentIdentity
        }
        return agentIdentity(forWorkspace: workspaceID)
            ?? workspace?.allTabs.lazy.compactMap { $0.conversationSession?.agent.agentIdentity }.first
    }
}

#if DEBUG
extension AppModel {
    static let conversationFixtureArgument = "--conversation-fixture"

    /// Shows a recorded conversation with no server, for screenshots.
    func openConversationFixtureIfRequested(arguments: [String] = ProcessInfo.processInfo.arguments) {
        guard let index = arguments.firstIndex(of: Self.conversationFixtureArgument),
              arguments.indices.contains(index + 1) else { return }
        perform {
            let data = try Data(contentsOf: URL(fileURLWithPath: arguments[index + 1]))
            let first = try JSONDecoder().decode(
                ConversationSequencedEvent.self, from: Data(data.prefix { $0 != UInt8(ascii: "\n") }))
            guard case .created(let summary) = first.event else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let transport = try ScriptedConversationTransport(jsonl: data)
            conversations.use(transport)
            conversations.start()
            observeConversationSummaries()
            openExistingConversation(summary)
            askFixtureQuestions(on: transport)
        }
    }

    /// Two questions asked together, one with previews, for the question card's screenshots. The
    /// scripted server already lists commands for the menu's.
    private func askFixtureQuestions(on transport: ScriptedConversationTransport) {
        let questions = [
            ConversationPrompt(
                prompt: "fixture-q1", turn: "fixture-turn", kind: .question, title: "How should a partial write be handled?",
                options: [
                    ConversationPromptOption(
                        id: "loop", label: "Write until done", description: "Loop on the remainder",
                        preview: "while !bytes.is_empty() {\n    let n = pty.write(bytes)?;\n    bytes = &bytes[n..];\n}"),
                    ConversationPromptOption(
                        id: "all", label: "Use write_all", description: "Let the standard library loop",
                        preview: "pty.write_all(bytes)?;"),
                ],
                blocking: true, group: "fixture-group", index: 0, count: 2),
            ConversationPrompt(
                prompt: "fixture-q2", turn: "fixture-turn", kind: .question, title: "Add a regression test?",
                options: [ConversationPromptOption(id: "yes", label: "Yes"), ConversationPromptOption(id: "no", label: "No")],
                blocking: true, group: "fixture-group", index: 1, count: 2),
        ]
        Task {
            do {
                for question in questions { try await transport.append(.promptRequested(question)) }
                try await transport.append(.stateChanged(ConversationState(kind: .waiting, waitingFor: .question)))
            } catch {
                errorDescription = error.localizedDescription
            }
        }
    }
}
#endif

/// What a conversation's file can do outside the app. There is deliberately no way to open one.
struct ConversationFileOpener {
    var reveal: @MainActor (URL) -> Void
    var wantsReveal: @MainActor () -> Bool
    /// Only ever given a `mailto:` link.
    var composeMail: @MainActor (URL) -> Void

    static let system = ConversationFileOpener(
        reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        wantsReveal: { NSEvent.modifierFlags.contains(.option) },
        composeMail: { NSWorkspace.shared.open($0) })
}
