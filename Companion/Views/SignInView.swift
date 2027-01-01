import MyTermUI
import SwiftUI

/// Which relay the sign-in uses: a hosted one, or an address typed for a self-hosted one.
struct SignInRelayChoice: Equatable {
    #if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK && targetEnvironment(simulator)
    var hosted = "https://" + TestRelayHook.relayHost
    #else
    var hosted = AppConfiguration.defaultHostedRelay.origin
    #endif
    var custom = ""

    /// nil until there is something to connect to.
    var origin: String? {
        let value = (hosted.isEmpty ? custom : hosted).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}

/// The only screen while signed out. Also shown over Settings to change accounts.
struct SignInView: View {
    let services: CompanionServices
    var signedIn: () -> Void = {}
    @State private var relay = SignInRelayChoice()
    @State private var enrollment: NativeCompanionEnrollment?
    @State private var attempt: Task<Void, Never>?
    @State private var attemptID: UUID?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                if services.hasLegacyPairing {
                    Section {
                        Text(AccountWording.upgrade).accessibilityIdentifier("sign-in-upgrade")
                    }
                }
                if let enrollment {
                    approval(enrollment)
                } else {
                    relaySection
                }
                Section {
                    // Reachable while signed out, which is when nothing else can carry the log off.
                    NavigationLink("Connection diagnostics") { DiagnosticsView() }
                        .accessibilityIdentifier("open-diagnostics")
                }
            }
            .tint(Theme.accent)
            .navigationTitle("Sign in")
            .alert("Sign in failed", isPresented: Binding(
                get: { errorMessage != nil || services.errorMessage != nil },
                set: {
                    if !$0 {
                        errorMessage = nil
                        services.errorMessage = nil
                    }
                }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? services.errorMessage ?? "")
            }
        }
        .onDisappear { cancel() }
    }

    private var relaySection: some View {
        Section {
            Picker("Relay", selection: $relay.hosted) {
                ForEach(AppConfiguration.hostedRelays, id: \.origin) { hosted in
                    Text(hosted.title).tag(hosted.origin)
                }
                Text("Self-hosted").tag("")
            }
            .accessibilityIdentifier("pairing-relay-picker")
            if relay.hosted.isEmpty {
                TextField("Relay address", text: $relay.custom, prompt: Text("https://"))
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            if attemptID != nil {
                ProgressView("Signing in…")
            }
            Button("Sign in with a passkey") { start() }
                .disabled(relay.origin == nil || attemptID != nil)
                .accessibilityIdentifier("sign-in-passkey")
        } header: {
            Text("Your MyTerm account")
        } footer: {
            Text(AccountWording.signingIn)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func approval(_ enrollment: NativeCompanionEnrollment) -> some View {
        Section {
            ShareLink(item: enrollment.requestID) {
                Label("Share device request", systemImage: "square.and.arrow.up")
            }
            LabeledContent("Request ID") {
                Text(enrollment.requestID).textSelection(.enabled).monospaced()
            }
            LabeledContent("Approval code") {
                Text(enrollment.approvalCode).textSelection(.enabled).monospacedDigit()
            }
            .accessibilityIdentifier("sign-in-approval-code")
            ProgressView("Waiting for approval…")
            Button("Start over") { cancel() }
        } header: {
            Text("Device approval")
        } footer: {
            Text(AccountWording.approveThisPhone)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func start() {
        guard attemptID == nil, let origin = relay.origin else { return }
        let id = UUID()
        attemptID = id
        attempt = Task {
            do {
                let value = try await services.beginNativeEnrollment(origin: origin)
                guard !Task.isCancelled, attemptID == id else { return }
                enrollment = value
                try await services.finishNativeEnrollment(value)
                guard attemptID == id else { return }
                attemptID = nil
                enrollment = nil
                signedIn()
            } catch {
                guard !Task.isCancelled, attemptID == id else { return }
                attemptID = nil
                enrollment = nil
                if !(error is CancellationError) { errorMessage = error.localizedDescription }
                await DiagnosticsLog.shared.record(category: "signin", "failed",
                                                   detail: error.localizedDescription)
            }
        }
    }

    private func cancel() {
        guard attemptID != nil else { return }
        attemptID = nil
        enrollment = nil
        attempt?.cancel()
        services.cancelSignIn()
    }
}
