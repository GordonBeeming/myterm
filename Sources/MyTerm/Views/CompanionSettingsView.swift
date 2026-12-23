import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI
import UniformTypeIdentifiers

struct CompanionSettingsView: View {
    private struct RelayDiscovery: Equatable {
        var choice: CompanionRelayChoice
        var address: String
    }

    @Bindable var companion: CompanionHostModel
    @State private var customRelayAddress = ""
    @State private var setupLink = ""
    @State private var workerRequest = ""
    @State private var nativeRequest = ""
    @State private var nativeApprovalCode = ""
    @State private var nativeApprovalMessage: String?
    @State private var nativeApprovalFailed = false
    @State private var nativeApprovalTask: Task<Void, Never>?
    @State private var pickingServerDirectory = false
    @State private var nativeServerDirectory: URL?
    @State private var detectedRelay: (choice: CompanionRelayChoice, address: String, worker: Bool)?
    @State private var relayChoice: CompanionRelayChoice?
    @State private var isEditingConnection = false
    @State private var pairingLinkCopyError: String?
    @State private var diagnosticsError: String?
    @State private var deviceToRevoke: PairedPeer?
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
        !companion.hasLinkedRelay || isEditingConnection || companion.requiresRelayEnrollment && !companion.usesWorkerRelay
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
                    if companion.requiresRelayEnrollment && !companion.usesWorkerRelay {
                        Text("This relay has upgraded. Connect your account here, then pair your devices again.")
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
                            companion.signIn(bootstrapURLText: connectionInput, discoverProtocol: true)
                        } else {
                            companion.signIn(relayAddress: connectionInput, discoverProtocol: true)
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
                    Text("Keep this Mac awake with MyTerm running so your devices can connect.")
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)
                }
            }

            if !showsLinkForm {
                if companion.usesWorkerRelay {
                    workerPairingCard
                } else {
                    legacyPairingCard
                }

                SettingsCard("Paired devices", insetRows: false) {
                    if companion.pairedPeers.isEmpty {
                        Text("No devices paired")
                            .foregroundStyle(Theme.textSecondary)
                            .padding(16)
                    } else {
                        ForEach(companion.pairedPeers, id: \.deviceID) { peer in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(peer.name)
                                    Text("Paired \(peer.pairedAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption)
                                        .foregroundStyle(Theme.textSecondary)
                                }
                                Spacer()
                                Button("Revoke", role: .destructive) { deviceToRevoke = peer }
                                    .disabled(companion.usesWorkerRelay && companion.status != .connected)
                                    .accessibilityLabel("Revoke \(peer.name)")
                                    .help("Remove this device’s access to this Mac")
                            }
                            .padding(.vertical, 11)
                            .padding(.horizontal, SettingsCard.rowInset)
                            if peer.deviceID != companion.pairedPeers.last?.deviceID {
                                SettingsRowDivider()
                            }
                        }
                    }
                    if let error = companion.pairedDeviceError {
                        Text(error)
                            .font(Theme.Font.ui(12))
                            .foregroundStyle(.red)
                            .padding(16)
                    }
                }

                deploymentCredentialCard

                SettingsCard("Terminal control") {
                    Toggle("Take control automatically", isOn: $takesControlAutomatically)
                        .toggleStyle(SettingsSwitchToggleStyle())
                    Text("Typing in a terminal that a phone or iPad controls takes control back, and "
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
                            Text("This Mac's log is filed beside what paired devices send.")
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
                if !companion.remoteControllers.isEmpty {
                    SettingsCard("Remote control") {
                        Text("Requesting control switches input and resizing to this Mac immediately.")
                            .font(Theme.Font.ui(12))
                            .foregroundStyle(Theme.textSecondary)
                        ForEach(companion.remoteControllers) { controller in
                            HStack {
                                Text("\(controller.deviceName) controls a terminal")
                                Spacer()
                                Button("Request control") {
                                    companion.takeControl(sessionID: controller.sessionID)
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
        .onChange(of: companion.workerApproval) { _, response in
            if response != nil { workerRequest = "" }
        }
        .onChange(of: companion.status) { _, status in
            if status == .connected && !companion.isSigningIn {
                setupLink = ""
                loadRelaySelection()
                isEditingConnection = false
            }
        }
        .alert(
            "Pair this device?",
            isPresented: Binding(
                get: { companion.pendingPairing != nil },
                set: { if !$0 { companion.answerPairing(approved: false) } }
            ),
            presenting: companion.pendingPairing
        ) { _ in
            Button("Pair") { companion.answerPairing(approved: true) }
            Button("Cancel", role: .cancel) { companion.answerPairing(approved: false) }
        } message: { prompt in
            Text("Allow \(prompt.deviceName) to access this Mac through the configured relay?")
        }
        .alert(
            "Revoke device access?",
            isPresented: Binding(
                get: { deviceToRevoke != nil },
                set: { if !$0 { deviceToRevoke = nil } }
            ),
            presenting: deviceToRevoke
        ) { peer in
            Button("Revoke", role: .destructive) { companion.revoke(peer: peer) }
            Button("Cancel", role: .cancel) {}
        } message: { peer in
            Text("\(peer.name) will need to pair again to access this Mac.")
        }
        .alert("Diagnostics could not be opened", isPresented: Binding(
            get: { diagnosticsError != nil },
            set: { if !$0 { diagnosticsError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(diagnosticsError ?? "")
        }
        .alert(
            "Pairing link could not be copied",
            isPresented: Binding(
                get: { pairingLinkCopyError != nil },
                set: { if !$0 { pairingLinkCopyError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(pairingLinkCopyError ?? "")
        }
    }

    private var workerPairingCard: some View {
        SettingsCard("Pair a device") {
            if companion.deploymentAccountReference != nil {
                TextField("MyTerm server device request", text: $nativeRequest)
                    .textFieldStyle(.roundedBorder)
                    .modifier(SettingsFieldOutline())
                    .disabled(nativeApprovalTask != nil)
                SecureField("Eight-digit approval code", text: $nativeApprovalCode)
                    .textFieldStyle(.roundedBorder)
                    .modifier(SettingsFieldOutline())
                    .disabled(nativeApprovalTask != nil)
                Button(nativeServerDirectory?.lastPathComponent ?? "Choose enrolled server state folder…") {
                    pickingServerDirectory = true
                }
                .disabled(nativeApprovalTask != nil)
                HStack {
                    Button(nativeApprovalTask == nil ? "Approve Companion" : "Approving…") { approveNativeDevice() }
                        .disabled(nativeApprovalTask != nil || nativeRequest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || EndpointApprovalCode(nativeApprovalCode) == nil || nativeServerDirectory == nil)
                    if nativeApprovalTask != nil {
                        Button("Cancel") { nativeApprovalTask?.cancel() }
                    }
                }
                if let nativeApprovalMessage {
                    Text(nativeApprovalMessage)
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(nativeApprovalFailed ? .red : Theme.textSecondary)
                }
                Divider()
            }
            if companion.workerApproval != nil {
                if let qr = companion.workerApprovalQRCode {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 250, height: 250)
                        .padding(12)
                        .background(.white, in: .rect(cornerRadius: 8))
                        .accessibilityLabel("Device approval QR code")
                }
                HStack {
                    Button("Copy approval", systemImage: "doc.on.doc") {
                        do { try companion.copyWorkerApproval() }
                        catch { pairingLinkCopyError = error.localizedDescription }
                    }
                    Button("Discard response") { companion.cancelPairing() }
                }
                Text("Scan or paste the approval on the device that requested it.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
            } else {
                SecureField("Device request", text: $workerRequest, prompt: Text("Paste the request from your iPhone or iPad"))
                    .textFieldStyle(.roundedBorder)
                    .modifier(SettingsFieldOutline())
                    .disabled(companion.status != .connected || companion.isApprovingWorkerDevice)
                Button(companion.isApprovingWorkerDevice ? "Approving…" : "Approve device") {
                    companion.approveWorkerDevice(requestCode: workerRequest.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .disabled(companion.status != .connected || companion.isApprovingWorkerDevice
                    || workerRequest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Text("Sign in to the same relay on the device and copy its request directly to this Mac.")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
                if let error = companion.workerApprovalError {
                    Text(error).font(Theme.Font.ui(12)).foregroundStyle(.red)
                }
            }
        }
        .onDisappear { nativeApprovalTask?.cancel() }
        .fileImporter(isPresented: $pickingServerDirectory, allowedContentTypes: [.folder]) { result in
            do { nativeServerDirectory = try result.get() }
            catch {
                nativeApprovalFailed = true
                nativeApprovalMessage = error.localizedDescription
            }
        }
    }

    private func approveNativeDevice() {
        guard nativeApprovalTask == nil, let code = EndpointApprovalCode(nativeApprovalCode),
              let directory = nativeServerDirectory else { return }
        let request = nativeRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        nativeApprovalMessage = nil
        nativeApprovalCode = ""
        nativeApprovalTask = Task {
            defer { nativeApprovalTask = nil }
            let accessing = directory.startAccessingSecurityScopedResource()
            defer { if accessing { directory.stopAccessingSecurityScopedResource() } }
            do {
                try await companion.approveNativeDevice(requestID: request, code: code, serverDirectory: directory)
                nativeRequest = ""
                nativeApprovalFailed = false
                nativeApprovalMessage = "Approval sent. Finish connecting in Companion."
            } catch is CancellationError {
                return
            } catch {
                nativeApprovalFailed = true
                nativeApprovalMessage = error.localizedDescription
            }
        }
    }

    private var legacyPairingCard: some View {
        SettingsCard("Pair a device") {
            HStack {
                Button("Show pairing code") { companion.beginPairing() }
                    .disabled(
                        companion.status != .connected
                            || companion.pairingQRCode != nil
                            || companion.pendingPairing != nil
                    )
                if companion.pairingQRCode != nil {
                    Button("Cancel") { companion.cancelPairing() }
                }
                Spacer()
                if let refresh = companion.pairingRefreshesAt,
                   let expiry = companion.pairingExpiresAt {
                    Text("Refreshes \(refresh, style: .relative) · Link valid \(expiry, style: .relative)")
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)
                }
            }

            if let qr = companion.pairingQRCode {
                VStack(alignment: .leading, spacing: 8) {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 132, height: 132)
                        .accessibilityLabel("Pairing QR code")
                    Button("Copy pairing link", systemImage: "doc.on.doc") {
                        do { try companion.copyPairingLink() }
                        catch { pairingLinkCopyError = error.localizedDescription }
                    }
                    .accessibilityHint("Copies the current one-use pairing link")
                }
            }

            Text("Scan the code with the other device, then approve it on this Mac.")
                .font(Theme.Font.ui(12))
                .foregroundStyle(Theme.textSecondary)
                .help("The code refreshes every 30 seconds. Each one-use link remains valid for 60 seconds.")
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
                    .help("Pause relay access for all paired devices until you reconnect")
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
