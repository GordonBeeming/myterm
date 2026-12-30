@preconcurrency import AVFoundation
import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI

struct AddHostView: View {
    let services: CompanionServices
    @Environment(\.dismiss) private var dismiss
    @State private var scannedCode: String?
    @State private var showingScanner = false
    @State private var isPairing = false
    @State private var pairingTask: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var selectedRelay = AppConfiguration.defaultHostedRelay.origin
    @State private var customRelay = ""
    @State private var workerEnrollment: WorkerEnrollmentAttempt?
    @State private var nativeEnrollment: NativeCompanionEnrollment?
    @State private var nativeAttemptID: UUID?

    private var enrollmentRelay: String {
        (selectedRelay.isEmpty ? customRelay : selectedRelay).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let nativeEnrollment {
                        ShareLink(item: nativeEnrollment.requestID) {
                            Label("Share device request", systemImage: "square.and.arrow.up")
                        }
                        LabeledContent("Approval code", value: nativeEnrollment.approvalCode)
                            .monospacedDigit()
                        ProgressView("Waiting for approval…")
                        Button("Start over") {
                            nativeAttemptID = nil
                            pairingTask?.cancel()
                            self.nativeEnrollment = nil
                        }
                    } else if let workerEnrollment {
                        ShareLink(item: workerEnrollment.request.code) {
                            Label("Share approval request", systemImage: "square.and.arrow.up")
                        }
                        Button("Scan Mac approval", systemImage: "qrcode.viewfinder") {
                            showingScanner = true
                        }
                        PasteButton(payloadType: String.self) { values in
                            if let value = values.first { startPairing(value) }
                        }
                        .accessibilityLabel("Paste Mac approval")
                        Button("Start over") { self.workerEnrollment = nil }
                    } else {
                        LabeledContent("Relay") {
                            Picker("Relay", selection: $selectedRelay) {
                                ForEach(AppConfiguration.hostedRelays, id: \.origin) { relay in
                                    Text(relay.title).tag(relay.origin)
                                }
                                Text("Self-hosted").tag("")
                            }
                            .labelsHidden()
                            .accessibilityIdentifier("pairing-relay-picker")
                        }
                        if selectedRelay.isEmpty {
                            TextField("Relay address", text: $customRelay, prompt: Text("https://"))
                                .textContentType(.URL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Button("Connect to a MyTerm server") { startNativeEnrollment() }
                            .disabled(enrollmentRelay.isEmpty)
                        Button("Sign in with a passkey") { startWorkerEnrollment() }
                            .disabled(enrollmentRelay.isEmpty)
                    }
                } header: {
                    Text(workerEnrollment == nil && nativeEnrollment == nil ? "Use your relay account" : "Device approval")
                        .foregroundStyle(Theme.textSecondary)
                } footer: {
                    Text(nativeEnrollment != nil
                         ? "Open Settings → Companion on a trusted Mac. Paste the device request and enter the approval code."
                         : workerEnrollment == nil
                             ? "On your Mac, find your relay in Settings → Companion."
                             : "Share the request with your Mac. Approve it there, then scan or paste the approval here.")
                        .foregroundStyle(Theme.textSecondary)
                }
                .disabled(isPairing)
                if workerEnrollment == nil && nativeEnrollment == nil {
                    Section {
                        Menu {
                            Button("Scan QR code", systemImage: "qrcode.viewfinder") { showingScanner = true }
                            PasteButton(payloadType: String.self) { values in
                                if let value = values.first { startPairing(value) }
                            }
                        } label: {
                            Label("Use a pairing code", systemImage: "qrcode.viewfinder")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .disabled(isPairing)
                        .accessibilityIdentifier("pair-mac")
                    } footer: {
                        Text("Use this if MyTerm on your Mac shows a pairing code.")
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                if isPairing {
                    Section {
                        ProgressView(workerEnrollment == nil ? "Signing in…" : "Pairing with your Mac…")
                    }
                }
            }
            .tint(Theme.accent)
            .navigationTitle("Add connection")
            .toolbar { Button("Cancel", role: .cancel) {
                nativeAttemptID = nil
                pairingTask?.cancel()
                services.cancelSignIn()
                dismiss()
            } }
            .sheet(isPresented: $showingScanner, onDismiss: {
                guard let value = scannedCode else { return }
                scannedCode = nil
                startPairing(value)
            }) {
                NavigationStack {
                    QRScannerView { value in
                        scannedCode = value
                        showingScanner = false
                    } onError: { message in
                        scannedCode = nil
                        showingScanner = false
                        errorMessage = message
                    }
                    .navigationTitle(workerEnrollment == nil ? "Scan pairing code" : "Scan Mac approval")
                    .toolbar {
                        Button("Cancel", role: .cancel) {
                            scannedCode = nil
                            showingScanner = false
                        }
                    }
                }
            }
            .alert("Pairing failed", isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) { Button("OK", role: .cancel) {} } message: { Text(errorMessage ?? "Unknown error") }
        }
        .interactiveDismissDisabled(isPairing)
    }

    private func startPairing(_ value: String) {
        guard !isPairing else { return }
        pairingTask = Task { await pair(value) }
    }

    private func startWorkerEnrollment() {
        guard !isPairing else { return }
        isPairing = true
        let relay = enrollmentRelay
        pairingTask = Task {
            defer { isPairing = false }
            do { workerEnrollment = try await services.beginWorkerEnrollment(origin: relay) }
            catch is CancellationError { return }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func startNativeEnrollment() {
        guard !isPairing else { return }
        let attemptID = UUID()
        nativeAttemptID = attemptID
        isPairing = true
        let relay = enrollmentRelay
        pairingTask = Task {
            do {
                let enrollment = try await services.beginNativeEnrollment(origin: relay)
                guard !Task.isCancelled, nativeAttemptID == attemptID else { return }
                nativeEnrollment = enrollment
                isPairing = false
                try await services.finishNativeEnrollment(enrollment)
                guard !Task.isCancelled, nativeAttemptID == attemptID else { return }
                nativeAttemptID = nil
                dismiss()
            } catch {
                guard !Task.isCancelled, nativeAttemptID == attemptID else { return }
                nativeAttemptID = nil
                nativeEnrollment = nil
                if !(error is CancellationError) { errorMessage = error.localizedDescription }
                isPairing = false
            }
        }
    }

    private func pair(_ value: String) async {
        guard !isPairing else { return }
        if let workerEnrollment {
            isPairing = true
            defer { isPairing = false }
            do {
                _ = try await services.finishWorkerEnrollment(workerEnrollment, approvalCode: value)
                dismiss()
            } catch is CancellationError {
                return
            } catch { errorMessage = error.localizedDescription }
            return
        }
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            errorMessage = invalidPairingMessage
            return
        }
        do { _ = try PairingTicket.decode(qrURL: url) }
        catch {
            errorMessage = invalidPairingMessage
            return
        }
        isPairing = true
        defer { isPairing = false }
        do {
            _ = try await services.pair(url: url)
            dismiss()
        } catch is CancellationError {
            return
        } catch { errorMessage = error.localizedDescription }
    }

    private var invalidPairingMessage: String {
        "This pairing code expired or is invalid. Show a new code in MyTerm’s Companion settings on your Mac."
    }
}

struct HostActionsView: View {
    let services: CompanionServices
    let scene: SceneModel
    let connectionID: SavedConnectionID
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isAliasFocused: Bool
    @State private var alias = ""
    @State private var aliasRejected = false

    var body: some View {
        NavigationStack {
            Form {
                if let host {
                    Section("Mac") {
                        TextField("Name", text: $alias, prompt: Text(host.name))
                            .accessibilityIdentifier("machine-alias")
                            .focused($isAliasFocused)
                            .contentShape(Rectangle())
                            .simultaneousGesture(TapGesture().onEnded { isAliasFocused = true })
                            .onSubmit { commitAlias() }
                        if aliasRejected {
                            Text("That name is too long. Keep it to \(MachinePreferencesStore.aliasByteLimit) bytes or fewer — emoji and accented letters each take several.")
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        if !alias.isEmpty {
                            Button("Use the name the Mac gave") {
                                alias = ""
                                commitAlias()
                            }
                        }
                        Toggle("Starred", isOn: Binding(
                            get: { services.isStarred(connectionID) },
                            set: { services.setStarred($0, for: connectionID) }
                        ))
                        LabeledContent("Relay", value: host.relay.canonicalOrigin)
                    }
                    Section {
                        Button("Reconnect") {
                            Task { await scene.connect(to: host, services: services) }
                            dismiss()
                        }
                        if !services.usesWorkerRelay(host) {
                            Button("Sign in again") {
                                Task {
                                    do {
                                        try await services.signInAgain(for: host)
                                        await scene.connect(to: host, services: services)
                                        dismiss()
                                    } catch { services.errorMessage = error.localizedDescription }
                                }
                            }
                        }
                        Button("Remove pairing", role: .destructive) {
                            Task {
                                await services.remove(host)
                                guard !services.savedHosts.contains(where: { $0.connectionID == host.connectionID })
                                else { return }
                                await scene.disconnect(ifConnectedTo: host.connectionID)
                                if !services.savedHosts.contains(where: { $0.hostID == host.hostID }) {
                                    await scene.browserProfileStores.removeStores(hostID: host.hostID)
                                }
                                dismiss()
                            }
                        }
                    }
                }
            }
            .navigationTitle("Manage Mac")
            .toolbar {
                Button("Done") {
                    // Dismissing over a rejected name would hide both the error and what was
                    // typed, and bring the old name back with no explanation.
                    if commitAlias() { dismiss() }
                }
            }
            .task { alias = services.preference(for: connectionID).alias ?? "" }
        }
    }

    /// Writes the typed alias, keeping it on screen when the store rejects it so the user can
    /// shorten what they wrote rather than watch it disappear. Returns whether it was stored.
    @discardableResult
    private func commitAlias() -> Bool {
        let stored = services.setAlias(alias, for: connectionID)
        aliasRejected = !stored
        return stored
    }

    private var host: SavedHostDescriptor? {
        services.savedHosts.first { SavedConnectionID($0) == connectionID }
    }
}

struct CompanionSettingsView: View {
    @AppStorage("workspacePresentation") private var workspacePresentation = WorkspacePresentationStyle.adaptive.rawValue
    @Environment(\.dismiss) private var dismiss
    let services: CompanionServices
    let scene: SceneModel
    @State private var confirmsNotificationReset = false
    @AppStorage(SessionInboxSection.settingKey) private var groupsInboxByStatus = false
    @AppStorage(CompanionTerminalSettings.fitsTerminalToScreenKey) private var fitsTerminalToScreen = false
    @AppStorage(CompanionTerminalSettings.matchesDeviceAppearanceKey) private var matchesDeviceAppearance = false
    @AppStorage(AutomaticRemoteControl.settingKey) private var takesControlAutomatically = false
    @AppStorage(CompanionConversationServer.settingKey) private var usesConversations = false
    @AppStorage(CompanionConversationServer.unifiedSkillTriggerKey) private var usesUnifiedSkillTrigger = false
    @AppStorage(CompanionConversationServer.readingWidthKey) private var usesConversationReadingWidth = false

    var body: some View {
        Form {
            Section("Workspace view") {
                Picker("Open workspaces", selection: $workspacePresentation) {
                    ForEach(WorkspacePresentationStyle.allCases, id: \.rawValue) { style in
                        Text(style.title).tag(style.rawValue)
                    }
                }
                Text("Adaptive panes use the Mac layout when space allows.")
                    .font(.footnote)
                    .foregroundStyle(Color(uiColor: .label).opacity(0.82))
            }
            Section("Terminal") {
                Toggle("Fit terminal to screen", isOn: $fitsTerminalToScreen)
                    .accessibilityIdentifier("terminal-fit-to-screen")
                Text("While another device has control, the text gets smaller so every column fits. The Mac's terminal does not change.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Match device light or dark mode", isOn: $matchesDeviceAppearance)
                    .accessibilityIdentifier("terminal-match-appearance")
                Text("Uses a light terminal in light mode and a dark terminal in dark mode. Colors that a program sets stay the same.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Take control automatically", isOn: $takesControlAutomatically)
                    .accessibilityIdentifier("terminal-take-control-automatically")
                Text("Opening a terminal, focusing it or typing in it takes control from another device, and the terminal resizes to this device. What you type is sent when the Mac agrees, and dropped if it does not.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Conversations") {
                Toggle("Use conversations (beta)", isOn: $usesConversations)
                    .accessibilityIdentifier("use-conversations")
                Text("For MyTerm servers: offers New conversation there. Conversations already there stay listed either way. On a paired Mac, the Mac's own setting decides.")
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
            Section("Notifications") {
                Toggle("Allow terminal alerts", isOn: Binding(
                    get: { services.notificationEnrollment.isEnabled },
                    set: { enabled in Task { await services.setNotificationsEnabled(enabled) } }
                ))
                .disabled(services.notificationEnrollment.isWorking)
                Text(services.notificationEnrollment.statusText)
                    .font(.footnote)
                    .foregroundStyle(Color(uiColor: .label).opacity(0.82))
                if services.notificationEnrollment.recoveryRequired {
                    Button("Reset local notification setup", role: .destructive) {
                        confirmsNotificationReset = true
                    }
                    .disabled(services.notificationEnrollment.isWorking)
                }
            }
            Section("Diagnostics") {
                NavigationLink("Connection diagnostics") { DiagnosticsView(scene: scene) }
                    .accessibilityIdentifier("open-diagnostics")
            }
            Section("Current workspace") {
                if let workspaceID = scene.selectedWorkspaceID,
                   let workspace = scene.projection?.workspaces.first(where: {
                       $0.id.rawValue == workspaceID
                   }), let preferences = workspace.preferences {
                    NavigationLink("Mac terminal settings") {
                        RemoteSettingsEditor(scene: scene, workspaceID: workspaceID,
                                             preferences: preferences)
                    }
                } else {
                    Text("Choose a workspace before changing its settings.")
                        .foregroundStyle(.secondary)
                }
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
        .alert("Reset local notification setup?", isPresented: $confirmsNotificationReset) {
            Button("Reset local setup", role: .destructive) {
                Task { await services.resetLocalNotificationSetup() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the saved notification session, grants, and routes from this device. Remote grants could not be revoked, so alerts may still arrive until notifications for MyTerm are disabled in iOS Settings.")
        }
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode, onError: onError) }

    func makeUIViewController(context: Context) -> ScannerViewController {
        let controller = ScannerViewController()
        controller.onCode = context.coordinator.onCode
        controller.onError = context.coordinator.onError
        return controller
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {}

    final class Coordinator {
        let onCode: (String) -> Void
        let onError: (String) -> Void
        init(onCode: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onCode = onCode
            self.onError = onError
        }
    }
}

final class ScannerViewController: UIViewController, @preconcurrency AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onError: ((String) -> Void)?
    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var didEmitCode = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        Task { await configureCamera() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    private func configureCamera() async {
        let granted: Bool
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: granted = true
        case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .video)
        default: granted = false
        }
        guard granted else {
            onError?("Camera access is required to scan a pairing code. You can paste the pairing URL instead.")
            return
        }
        guard let camera = AVCaptureDevice.default(for: .video) else {
            onError?("No camera is available. Paste the pairing URL instead.")
            return
        }
        let input: AVCaptureDeviceInput
        do { input = try AVCaptureDeviceInput(device: camera) }
        catch {
            onError?("The camera could not start: \(error.localizedDescription)")
            return
        }
        guard session.canAddInput(input) else {
            onError?("The camera input is unavailable. Paste the pairing URL instead.")
            return
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onError?("QR scanning is unavailable. Paste the pairing URL instead.")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)
        self.preview = preview
        followInterfaceOrientation(camera: camera, preview: preview)
        session.startRunning()
    }

    /// Keeps the preview upright as the device rotates. The coordinator publishes
    /// the angle that levels the horizon for the current interface orientation.
    private func followInterfaceOrientation(camera: AVCaptureDevice, preview: AVCaptureVideoPreviewLayer) {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: preview)
        rotationCoordinator = coordinator
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview,
                                                  options: [.initial, .new]) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            // The coordinator delivers its observations on the main queue.
            MainActor.assumeIsolated { self?.applyPreviewRotation(angle) }
        }
    }

    private func applyPreviewRotation(_ angle: CGFloat) {
        guard let connection = preview?.connection,
              connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard let code = metadataObjects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first else {
            return
        }
        guard !didEmitCode else { return }
        didEmitCode = true
        session.stopRunning()
        onCode?(code)
    }
}
