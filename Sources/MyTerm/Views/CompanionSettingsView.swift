import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI

struct CompanionSettingsView: View {
    private struct RelayDiscovery: Equatable {
        var choice: CompanionRelayChoice
        var address: String
    }

    @Bindable var companion: CompanionHostModel
    @State private var customRelayAddress = ""
    @State private var setupLink = ""
    @State private var detectedRelay: (choice: CompanionRelayChoice, address: String, worker: Bool)?
    @State private var relayChoice: CompanionRelayChoice?
    @State private var isEditingConnection = false
    @State private var diagnosticsError: String?
    @AppStorage(CompanionHostModel.collectConnectionLogKey) private var collectsConnectionLog = false
    @AppStorage(AutomaticRemoteControl.settingKey) private var takesControlAutomatically = false

    init(companion: CompanionHostModel) {
        _companion = Bindable(wrappedValue: companion)
        _collectsConnectionLog = AppStorage(
            wrappedValue: false, CompanionHostModel.collectConnectionLogKey, store: companion.connectionLogDefaults
        )
    }

    @ViewBuilder
    private var deploymentCredentialCard: some View {
        if let reference = companion.deploymentAccountReference {
            DeploymentCredentialsView(companion: companion, reference: reference)
                .id("\(reference.relay.canonicalOrigin)/\(reference.accountID)")
        }
    }

    private var showsLinkForm: Bool {
        !companion.hasLinkedRelay || isEditingConnection || companion.requiresRelayEnrollment
    }

    private var relayChoices: [CompanionRelayChoice] {
        CompanionRelayChoice.choices(channel: companion.channel, release: Bundle.main.releaseChannel)
    }

    private var selectedRelay: CompanionRelayChoice {
        relayChoice ?? CompanionRelayChoice.initial(savedAddress: companion.relayText, choices: relayChoices)
    }

    private var connectionInput: String {
        let value = switch selectedRelay {
        case .selfHosted: customRelayAddress
        case .setupLink: setupLink
        default: selectedRelay.origin ?? ""
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var connectionInProgress: Bool {
        companion.isSigningIn || companion.status == .connecting
    }

    private var canSubmit: Bool {
        guard !connectionInProgress, !connectionInput.isEmpty, unavailableRelayMessage == nil else { return false }
        if selectedRelay == .selfHosted {
            guard let url = URL(string: connectionInput) else { return false }
            return (try? RelayEndpoint(url)) != nil
        }
        return true
    }

    private var unavailableRelayMessage: String? {
        let endpoint: RelayEndpoint?
        if selectedRelay == .setupLink {
            endpoint = try? CompanionHostModel.parseBootstrapLink(connectionInput).endpoint
        } else {
            endpoint = URL(string: connectionInput).flatMap { try? RelayEndpoint($0) }
        }
        guard let endpoint else { return nil }
        return CompanionRelayChoice.unavailableMessage(for: endpoint, channel: companion.channel,
                                                       release: Bundle.main.releaseChannel)
    }

    private var availableWorkerRelay: Bool {
        detectedRelay?.choice == selectedRelay && detectedRelay?.address == connectionInput
            && detectedRelay?.worker == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if showsLinkForm {
                SettingsCard("Link this Mac") {
                    if companion.requiresRelayEnrollment {
                        Text("Phones no longer connect to this app. Sign in to put this Mac on your account.")
                            .font(Theme.Font.ui(12))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    LabeledContent("Relay") {
                        Picker("Relay", selection: Binding(get: { selectedRelay }, set: { relayChoice = $0 })) {
                            ForEach(relayChoices, id: \.self) { choice in
                                Text(choice.title).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    .pickerStyle(.menu)
                    .disabled(connectionInProgress)

                    switch selectedRelay {
                    case .selfHosted:
                        LabeledContent("Relay address") {
                            TextField("Relay address", text: $customRelayAddress, prompt: Text("https://relay.example.com"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .modifier(SettingsFieldOutline())
                                .disabled(connectionInProgress)
                        }
                    case .setupLink:
                        LabeledContent("Setup link") {
                            SecureField("Setup link", text: $setupLink, prompt: Text("Paste your setup link"))
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .modifier(SettingsFieldOutline())
                                .disabled(connectionInProgress)
                        }
                    default:
                        if let origin = selectedRelay.origin {
                            LabeledContent("Relay address") {
                                Text(origin)
                                    .font(Theme.Font.mono(12))
                                    .foregroundStyle(Theme.textSecondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }

                    if let unavailableRelayMessage {
                        Text(unavailableRelayMessage).font(Theme.Font.ui(12)).foregroundStyle(.red)
                    }
                    Button(companion.isSigningIn ? "Waiting for sign-in…" : companion.status == .connecting ? "Connecting…" : selectedRelay == .setupLink ? "Open setup link" : "Sign in") {
                        if selectedRelay == .setupLink {
                            companion.signIn(bootstrapURLText: connectionInput)
                        } else {
                            companion.signIn(relayAddress: connectionInput)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)

                    if availableWorkerRelay && selectedRelay != .setupLink {
                        Button("Create an account") {
                            companion.signIn(relayAddress: connectionInput, registerWorkerAccount: true)
                        }
                        .disabled(!canSubmit)
                    }

                    approvalSteps

                    if companion.isSigningIn {
                        Button("Cancel sign-in", role: .cancel) { companion.cancelSignIn() }
                    } else if companion.status == .connecting {
                        Button("Cancel connection", role: .cancel) { companion.disconnect() }
                    } else if companion.hasLinkedRelay && isEditingConnection {
                        Button("Cancel editing") {
                            setupLink = ""
                            loadRelaySelection()
                            isEditingConnection = false
                        }
                    }

                    if !companion.isSigningIn {
                        if case .failed = companion.status { statusLabel }
                        if let notice = companion.signInNotice {
                            Text(notice).font(Theme.Font.ui(12)).foregroundStyle(.red)
                        }
                    }
                }
            } else {
                SettingsCard("Relay") {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) {
                            relayDetails
                            Spacer(minLength: 12)
                            relayActions
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            relayDetails
                            relayActions
                        }
                    }
                    Text(companion.serverAccount?.isReady == true
                         ? "Keep this Mac awake so your devices can connect. MyTerm does not need to be open."
                         : "Keep this Mac awake so its server can finish joining your account.")
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)
                }
            }

            if !showsLinkForm {
                thisMacCard

                // Only the account's own server can list or remove devices.
                if let server = companion.serverAccount, server.isReady, !companion.isJoinedMac {
                    ServerAccountDevicesCard(server: server)
                }

                deploymentCredentialCard

                SettingsCard("Terminal control") {
                    Toggle("Take control automatically", isOn: $takesControlAutomatically)
                        .toggleStyle(SettingsSwitchToggleStyle())
                    Text("Typing in a terminal that another device controls takes control back, and "
                         + "the terminal returns to this Mac's size. The terminal shows which device "
                         + "sizes it, with Take over.")
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)
                }

                if let diagnostics = companion.diagnosticsDirectory {
                    SettingsCard("Diagnostics") {
                        Toggle("Record this Mac's connection", isOn: $collectsConnectionLog)
                            .toggleStyle(SettingsSwitchToggleStyle())
                            .onChange(of: collectsConnectionLog) { _, enabled in
                                Task { await CompanionConnectionLog.shared.setEnabled(enabled) }
                            }
                        Text("Logs when this Mac connects, reconnects and loses its relay "
                             + "connection, and how large a terminal's checkpoint was. It never "
                             + "records terminal output.")
                            .font(Theme.Font.ui(12))
                            .foregroundStyle(Theme.textSecondary)
                        HStack {
                            Text("The log stays on this Mac.")
                                .font(Theme.Font.ui(12))
                                .foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Button("Show in Finder") {
                                do {
                                    try FileManager.default.createDirectory(
                                        at: diagnostics, withIntermediateDirectories: true
                                    )
                                    NSWorkspace.shared.activateFileViewerSelecting([diagnostics])
                                } catch {
                                    diagnosticsError = error.localizedDescription
                                }
                            }
                        }
                    }
                }
            }
        }
        .onAppear { if relayChoice == nil { loadRelaySelection() } }
        .task(id: showsLinkForm ? RelayDiscovery(choice: selectedRelay, address: connectionInput) : nil) {
            let choice = selectedRelay
            let address = connectionInput
            guard showsLinkForm, choice != .setupLink, unavailableRelayMessage == nil,
                  let url = URL(string: address), let endpoint = try? RelayEndpoint(url) else { return }
            do {
                if choice == .selfHosted { try await Task.sleep(for: .milliseconds(600)) }
                let worker = try await CloudflareRelayClient(relay: endpoint).supportsNativeRelay()
                try Task.checkCancellation()
                detectedRelay = (choice, address, worker)
            } catch {
                if !Task.isCancelled { detectedRelay = nil }
            }
        }
        .onChange(of: companion.status) { _, status in
            if status == .connected && !companion.isSigningIn {
                setupLink = ""
                loadRelaySelection()
                isEditingConnection = false
            }
        }
        .alert("Diagnostics could not be opened", isPresented: Binding(
            get: { diagnosticsError != nil },
            set: { if !$0 { diagnosticsError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(diagnosticsError ?? "")
        }
    }

    /// What a second Mac is waiting on: the app first, then its server.
    @ViewBuilder
    private var approvalSteps: some View {
        if let request = companion.approvalRequest {
            AccountApprovalRequestView(title: "Step 1 of 2: approve this app", request: request,
                                       approver: companion.approverName,
                                       accountDirectory: companion.serverAccount?.accountDirectory)
        }
        if case .awaitingApproval(let request) = companion.serverAccount?.enrollment {
            AccountApprovalRequestView(title: "Step 2 of 2: approve this Mac's server", request: request,
                                       approver: companion.approverName,
                                       accountDirectory: companion.serverAccount?.accountDirectory)
        }
    }

    private var hasApprovalSteps: Bool {
        if companion.approvalRequest != nil { return true }
        if case .awaitingApproval = companion.serverAccount?.enrollment { return true }
        return false
    }

    private var thisMacCard: some View {
        SettingsCard(companion.isJoinedMac ? "Adding devices" : "Add a device") {
            // An empty row would still be given a divider.
            if hasApprovalSteps {
                approvalSteps
            }
            if let server = companion.serverAccount {
                if !companion.isJoinedMac {
                    ServerApprovalSection(server: server)
                } else {
                    joinedMacStatus(server)
                }
            }
        }
    }

    @ViewBuilder
    private func joinedMacStatus(_ server: ServerAccountController) -> some View {
        switch server.enrollment {
        case .needsJoin:
            Text("This Mac is on your account. Its server still has to join.")
                .font(Theme.Font.ui(12))
            Button("Finish Joining") { companion.finishJoining() }
        case .failed(let reason):
            Text(reason).font(Theme.Font.ui(12)).foregroundStyle(.red).textSelection(.enabled)
            Button("Try Again") { companion.finishJoining() }
        case .adopting, .joining:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Joining this Mac's server to the account…")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
            }
        case .notStarted, .awaitingApproval, .ready:
            Text("Approve new devices on \(companion.approverName ?? "your first Mac"). It has to be on, "
                 + "and MyTerm does not need to be open there.")
                .font(Theme.Font.ui(12))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func loadRelaySelection() {
        let selected = CompanionRelayChoice.initial(savedAddress: companion.relayText, choices: relayChoices)
        relayChoice = selected
        customRelayAddress = selected == .selfHosted ? companion.relayText : ""
    }

    private var relayDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            statusLabel
            Text(URL(string: companion.relayText).flatMap { try? RelayEndpoint($0) }?.hostedRelay?.title ?? "Self-hosted")
                .font(Theme.Font.ui(12))
                .foregroundStyle(Theme.textSecondary)
            Text(companion.relayText)
                .font(Theme.Font.mono(12))
                .foregroundStyle(Theme.textSecondary)
                .textSelection(.enabled)
        }
    }

    private var relayActions: some View {
        HStack {
            Button("Change relay or recover passkey…") {
                loadRelaySelection()
                isEditingConnection = true
            }
            .disabled(companion.isSigningIn || companion.status == .connecting)
            if companion.isSigningIn {
                Button("Cancel sign-in", role: .cancel) { companion.cancelSignIn() }
            } else if companion.status == .connecting {
                Button("Cancel connection", role: .cancel) { companion.disconnect() }
            } else if companion.status == .connected {
                Button("Disconnect") { companion.disconnect() }
                    .help("Stop syncing with your account until you reconnect. The server on this Mac keeps serving.")
            } else {
                Button(companion.needsSignIn ? "Sign in again" : "Reconnect") { companion.connect() }
            }
        }
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch companion.status {
        case .notConfigured: Label("Not configured", systemImage: "circle")
        case .signedOut: Label("Signed out", systemImage: "person.crop.circle.badge.xmark")
        case .signInRequired(let reason):
            Label("Sign in required", systemImage: "person.crop.circle.badge.xmark")
                .foregroundStyle(.orange)
            Text(reason.message)
                .font(Theme.Font.ui(12))
                .foregroundStyle(Theme.textSecondary)
        case .disconnected: Label("Disconnected", systemImage: "network.slash")
        case .connecting: Label("Connecting", systemImage: "arrow.triangle.2.circlepath")
        case .connected:
            HStack(spacing: 7) {
                Circle().fill(Theme.success).frame(width: 8, height: 8).accessibilityHidden(true)
                Text("Connected")
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }
}
