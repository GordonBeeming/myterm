import MyTermCore
import MyTermRemote
import MyTermBrowserSync
import MyTermUI
import SwiftUI

struct CompanionSettingsView: View {
    @AppStorage("workspacePresentation") private var workspacePresentation = WorkspacePresentationStyle.adaptive.rawValue
    @Environment(\.dismiss) private var dismiss
    let services: CompanionServices
    let scene: SceneModel
    @State private var confirmsSignOut = false
    @State private var confirmsSwitch = false
    @State private var switchesAccount = false
    @State private var discarding: Departure?
    @State private var isLeaving = false
    /// The account whose changes are held while it is being left.
    @State private var leaving: AccountModel?

    private var isDeparting: Bool { isLeaving || discarding != nil || switchesAccount }

    private enum Departure { case signOut, switchAccount }

    /// Sends what is waiting before this account is left, and asks when that does not work.
    private func leave(_ departure: Departure) {
        // With the relay away the attempt only ends when it times out, so say what is happening.
        isLeaving = true
        holdEdits()
        Task {
            if await services.hasUnsentChanges() { discarding = departure } else { await finish(departure) }
            isLeaving = false
        }
    }

    private func discard(_ departure: Departure) {
        isLeaving = true
        holdEdits()
        Task {
            await finish(departure)
            isLeaving = false
        }
    }

    private func finish(_ departure: Departure) async {
        switch departure {
        case .signOut: await services.signOut()
        case .switchAccount: switchesAccount = true
        }
    }

    private func holdEdits() {
        guard leaving == nil, let account = services.account else { return }
        account.holdEdits()
        leaving = account
    }

    private func releaseEdits() {
        leaving?.releaseEdits()
        leaving = nil
    }
    @AppStorage(SessionInboxSection.settingKey) private var groupsInboxByStatus = false
    @AppStorage(CompanionTerminalSettings.fitsTerminalToScreenKey) private var fitsTerminalToScreen = false
    @AppStorage(CompanionTerminalSettings.matchesDeviceAppearanceKey) private var matchesDeviceAppearance = false
    @AppStorage(AutomaticRemoteControl.settingKey) private var takesControlAutomatically = false
    @AppStorage(CompanionConversationServer.settingKey)
    private var usesConversations = CompanionConversationServer.settingDefault
    @AppStorage(CompanionConversationServer.unifiedSkillTriggerKey) private var usesUnifiedSkillTrigger = false
    @AppStorage(CompanionConversationServer.readingWidthKey) private var usesConversationReadingWidth = false

    var body: some View {
        Form {
            if let account = scene.account {
                Section("Account") {
                    LabeledContent("Account", value: account.displayName)
                    LabeledContent("This device", value: UIDevice.current.name)
                    if let notice = account.status.notice {
                        Text(notice).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Sign in to another account") { confirmsSwitch = true }
                        .accessibilityIdentifier("switch-account")
                        .disabled(isLeaving)
                    Button("Sign out", role: .destructive) { confirmsSignOut = true }
                        .accessibilityIdentifier("sign-out")
                        .disabled(isLeaving)
                    if isLeaving {
                        ProgressView("Sending changes…").accessibilityIdentifier("leaving-account")
                    }
                }
                Section("Servers") {
                    if account.servers.isEmpty {
                        Text(AccountWording.addAServer).font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(account.servers, id: \.id) { server in
                        LabeledContent(server.name, value: account.state(of: server.id).title)
                    }
                }
                if let signIns = account.browserSignIns {
                    Section("Browser sign-ins") {
                        ForEach(account.servers, id: \.id) { server in
                            if let client = account.client(for: server.id) {
                                LabeledContent(server.name) {
                                    BrowserSignInSettings(signIns: signIns, serverID: server.id,
                                                          serverName: server.name, client: client)
                                }
                            }
                        }
                        ForEach(account.layout?.workspaces.filter { $0.browserPolicies.isEmpty && !$0.mobileBrowserFallback } ?? []) { workspace in
                            LabeledContent(workspace.title) {
                                Button("Allow for verified devices") {
                                    Task {
                                        do { try await account.allowMobileBrowserSharing(workspaceID: workspace.id.accountUUID) }
                                        catch { account.errorMessage = "Couldn’t publish browser sharing consent: \(error.localizedDescription)" }
                                    }
                                }
                            }
                            .accessibilityIdentifier("publish-browser-consent-\(workspace.id)")
                        }
                        Text("Verify this device once with a code shown by an approved device. Sign-ins then sync across this account's servers.")
                            .font(.footnote).foregroundStyle(.secondary)
                        if account.layout?.workspaces.contains(where: {
                            $0.browserPolicies.values.contains(where: { !$0.allowed })
                        }) == true {
                            Text("Sharing is off for some profiles. To resume, turn sharing on in the Mac’s browser settings. If the Mac was removed, clear its setting on the approving Mac.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section("Workspace view") {
                Picker("Open workspaces", selection: $workspacePresentation) {
                    ForEach(WorkspacePresentationStyle.allCases, id: \.rawValue) { style in
                        Text(style.title).tag(style.rawValue)
                    }
                }
                Text("Adaptive panes use the split layout when space allows.")
                    .font(.footnote)
                    .foregroundStyle(Color(uiColor: .label).opacity(0.82))
            }
            Section("Terminal") {
                Toggle("Fit terminal to screen", isOn: $fitsTerminalToScreen)
                    .accessibilityIdentifier("terminal-fit-to-screen")
                Text("While another device has control, the text gets smaller so every column fits. The terminal's size on its server does not change.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Match device light or dark mode", isOn: $matchesDeviceAppearance)
                    .accessibilityIdentifier("terminal-match-appearance")
                Text("Uses a light terminal in light mode and a dark terminal in dark mode. Colors that a program sets stay the same.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Take control automatically", isOn: $takesControlAutomatically)
                    .accessibilityIdentifier("terminal-take-control-automatically")
                Text("Opening a terminal, focusing it or typing in it takes control from another device, and the terminal resizes to this device. What you type is sent when the server agrees, and dropped if it does not.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Conversations") {
                Toggle("Use conversations (beta)", isOn: $usesConversations)
                    .accessibilityIdentifier("use-conversations")
                Text("Offers New conversation. Turn it off to hide that. Conversation tabs already in a workspace stay either way.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if usesConversations {
                    Toggle("Use / for skills in every agent (beta)", isOn: $usesUnifiedSkillTrigger)
                        .accessibilityIdentifier("unified-skill-trigger")
                    Text("Type / for skills in Codex as you do in Claude Code. MyTerm sends them to Codex as $skill.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                // A phone's pane is narrower than the reading width, so there is nothing to choose.
                if UIDevice.current.userInterfaceIdiom == .pad {
                    Toggle("Keep conversations to a reading width", isOn: $usesConversationReadingWidth)
                        .accessibilityIdentifier("conversation-reading-width")
                }
            }
            Section("Inbox") {
                Toggle("Group by status", isOn: $groupsInboxByStatus)
                    .accessibilityIdentifier("inbox-group-by-status")
                Text("Shows working sessions above done sessions, with the time of each agent's last change.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Diagnostics") {
                NavigationLink("Connection diagnostics") { DiagnosticsView() }
                    .accessibilityIdentifier("open-diagnostics")
            }
        }
        .navigationTitle("Settings")
        .accessibilityIdentifier("companion-settings")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
                    .accessibilityIdentifier("close-settings")
            }
        }
        .confirmationDialog("Sign out of this account?", isPresented: $confirmsSignOut,
                            titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { leave(.signOut) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the account's keys, saved workspaces, drafts and browser data from this device. "
                 + "Your workspaces and running sessions stay on your account.")
        }
        .confirmationDialog("Sign in to another account?", isPresented: $confirmsSwitch,
                            titleVisibility: .visible) {
            Button("Continue") { leave(.switchAccount) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This account is removed from this device once the other sign-in works.")
        }
        .confirmationDialog("Some changes haven't reached your account", isPresented: Binding(
            get: { discarding != nil }, set: { if !$0 { discarding = nil } }
        ), titleVisibility: .visible, presenting: discarding) { departure in
            Button("Discard changes and continue", role: .destructive) { discard(departure) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("MyTerm couldn't send workspace changes made on this device, or stop the sessions of tabs "
                 + "closed here. Cancel and try again once you're connected, or those changes are lost and "
                 + "the sessions keep running.")
        }
        .onChange(of: isDeparting) { _, departing in if !departing { releaseEdits() } }
        .onDisappear { releaseEdits() }
        .sheet(isPresented: $switchesAccount) {
            SignInView(services: services) {
                switchesAccount = false
                dismiss()
            }
            .overlay(alignment: .topTrailing) {
                Button("Cancel") { switchesAccount = false }.padding()
            }
        }
    }
}
