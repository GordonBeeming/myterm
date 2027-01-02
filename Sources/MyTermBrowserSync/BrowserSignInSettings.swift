import MyTermRemote
import SwiftUI

@MainActor
public struct BrowserSignInSettings: View {
    private let signIns: BrowserSignIns
    private let serverID: String
    private let serverName: String
    private let client: AccountServerClient
    @State private var presented = false

    public init(signIns: BrowserSignIns, serverID: String, serverName: String, client: AccountServerClient) {
        self.signIns = signIns
        self.serverID = serverID
        self.serverName = serverName
        self.client = client
    }

    public var body: some View {
        Button {
            signIns.refreshTrust()
            presented = true
        } label: {
            Label(signIns.verified ? "Manage shared sign-ins" : "Share browser sign-ins",
                  systemImage: signIns.verified ? "lock.shield.fill" : "lock.shield")
        }
        .sheet(isPresented: $presented) {
            VerificationSheet(signIns: signIns, serverID: serverID, serverName: serverName, client: client)
        }
    }
}

@MainActor
private struct VerificationSheet: View {
    let signIns: BrowserSignIns
    let serverID: String
    let serverName: String
    let client: AccountServerClient
    @Environment(\.dismiss) private var dismiss
    @State private var digits = ""
    @State private var offer = ""
    @State private var running = false
    @State private var success = false
    @State private var failed = false
    @State private var recovery: BrowserSignIns.Recovery?
    @State private var confirmReset = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Shared browser sign-ins", systemImage: "lock.shield")
                .font(.title2.bold())
            Text("Verify your devices once using \(serverName) on both. Verified devices can use your signed-in websites and sign you out across matching browser profiles on this account.")
                .fixedSize(horizontal: false, vertical: true)
            if success {
                Label("Device verified", systemImage: "checkmark.circle.fill")
                Text("Reload open pages to use shared sign-ins.")
            } else if running {
                if !offer.isEmpty {
                    Text("Enter this code on your other device. Keep it private.")
                    Text(offer).font(.largeTitle.monospacedDigit()).privacySensitive()
                        .accessibilityLabel(offer.map(String.init).joined(separator: " "))
                }
                ProgressView("Waiting for verification…")
            } else {
                Button("Show a one-time code") { start(joining: false) }
                    .buttonStyle(.borderedProminent)
                if !signIns.verified {
                    Divider()
                    Text("Have a code from your other device?")
                    SecureField("Eight-digit code", text: $digits)
                        .textFieldStyle(.roundedBorder)
                        .privacySensitive()
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .onChange(of: digits) { _, value in
                            digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(8))
                        }
                    Button("Verify this device") { start(joining: true) }
                        .disabled(digits.count != 8)
                } else {
                    Button("Stop sharing on this device", role: .destructive) { confirmReset = true }
                }
            }
            ForEach(signIns.recoveries.values.filter { $0.server == serverID }.sorted {
                $0.id.uuidString < $1.id.uuidString
            }) { request in
                if request.reason == .unseeded {
                    Text("Open this profile on the first device to share its sign-ins, or start with this device’s cookies.")
                } else {
                    Text("The shared copy changed or is unavailable. Your local sign-ins are unchanged.")
                }
                Button("Restore profile \(request.id.uuidString.prefix(8)) from this device…") {
                    recovery = request
                }
            }
            if failed {
                Text("Couldn’t verify. Check both devices are connected to the same updated server and try a new code.")
                    .foregroundStyle(.red)
            }
            if let problem = signIns.problem { Text(problem).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button(running ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(maxWidth: 460)
        #if os(macOS)
        .frame(width: 460)
        #endif
        .confirmationDialog("Stop sharing sign-ins?", isPresented: $confirmReset) {
            Button("Forget verification", role: .destructive) {
                do { try signIns.reset(); dismiss() }
                catch { signIns.problem = "Couldn’t remove verification. Unlock this device and try again." }
            }
        } message: {
            Text("This device will keep its local sign-ins. To share again, enter a new code from another verified device.")
        }
        .confirmationDialog("Replace shared sign-ins?", isPresented: Binding(
            get: { recovery != nil }, set: { if !$0 { recovery = nil } }
        ), presenting: recovery) { request in
            if case .replaced = request.reason {
                Button("Use the shared copy") {
                    Task {
                        do { try await signIns.recover(request, useShared: true) }
                        catch { signIns.problem = "The shared copy changed. Check this profile again." }
                    }
                }
            }
            Button("Use this device’s sign-ins", role: .destructive) {
                Task {
                    do { try await signIns.recover(request) }
                    catch { signIns.problem = "Couldn’t restore this profile. Check the connection and try again." }
                }
            }
        } message: { _ in
            Text("This replaces the unavailable copy with this device’s current cookies. Other verified devices may be signed in or out. If a server is offline, try reconnecting first.")
        }
        .onDisappear {
            if running { signIns.pairing?.cancel() }
            digits = ""
            offer = ""
        }
    }

    private func start(joining: Bool) {
        guard !running, signIns.pairing == nil, signIns.active else { return }
        let code = digits
        let epoch = signIns.epoch
        digits = ""
        failed = false
        running = true
        signIns.problem = nil
        let show: @MainActor @Sendable (String) -> Void = { value in
            if running, signIns.epoch == epoch { offer = value }
        }
        signIns.pairing = Task {
            defer {
                if signIns.epoch == epoch { signIns.pairing = nil }
                running = false
                offer = ""
            }
            do {
                let key = try await client.browserLayoutKey()
                try Task.checkCancellation()
                let trust = signIns.trust(serverID: serverID, key: key)
                if joining {
                    _ = try await trust.join(code: code, mailbox: client)
                } else {
                    _ = try await trust.offer(mailbox: client, beforeGrant: { [signIns] in
                        try await signIns.publishBeforeGrant()
                    }, show: { value in await show(value) })
                }
                try Task.checkCancellation()
                guard signIns.epoch == epoch else { return }
                success = true
                await signIns.verifiedNow()
            } catch {
                failed = !Task.isCancelled
            }
        }
    }
}
