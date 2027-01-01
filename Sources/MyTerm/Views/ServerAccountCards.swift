import MyTermRemote
import MyTermUI
import SwiftUI

/// Where this Mac's server stands on the account, and approving a device through it.
struct ServerApprovalSection: View {
    let server: ServerAccountController
    @State private var request = ""
    @State private var code = ""
    @State private var message: String?
    @State private var failed = false
    @State private var approval: Task<Void, Never>?

    var body: some View {
        switch server.enrollment {
        case .notStarted:
            caption("This Mac's server joins the account once it is linked and connected.")
        case .awaitingApproval, .needsJoin:
            // Only a Mac that joined another's account gets here, and it does not approve.
            EmptyView()
        case .adopting, .joining:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                caption(server.enrollment == .adopting ? "Preparing this Mac's server…"
                                                        : "Joining this Mac's server to the account…")
            }
        case .failed(let reason):
            Text(reason).font(Theme.Font.ui(12)).foregroundStyle(.red).textSelection(.enabled)
            Button("Try Again") { server.retry() }
        case .ready:
            form
        }
    }

    @ViewBuilder
    private var form: some View {
        TextField("Device request", text: $request, prompt: Text("Request shown on the new device"))
            .textFieldStyle(.roundedBorder)
            .modifier(SettingsFieldOutline())
            .disabled(approval != nil)
        SecureField("Eight-digit approval code", text: $code)
            .textFieldStyle(.roundedBorder)
            .modifier(SettingsFieldOutline())
            .disabled(approval != nil)
        HStack {
            Button(approval == nil ? "Approve" : "Approving…") { approve() }
                .disabled(approval != nil || trimmedRequest.isEmpty || EndpointApprovalCode(code) == nil)
            if approval != nil {
                Button("Cancel") { approval?.cancel() }
            }
        }
        if let message {
            Text(message).font(Theme.Font.ui(12)).foregroundStyle(failed ? .red : Theme.textSecondary)
        }
    }

    private var trimmedRequest: String { request.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func caption(_ text: String) -> some View {
        Text(text).font(Theme.Font.ui(12)).foregroundStyle(Theme.textSecondary)
    }

    private func approve() {
        guard approval == nil, EndpointApprovalCode(code) != nil else { return }
        let requested = trimmedRequest
        let entered = code.filter(\.isNumber)
        code = ""
        message = nil
        approval = Task {
            defer { approval = nil }
            do {
                let approved = try await server.approve(requestID: requested, code: entered)
                request = ""
                failed = false
                message = "Approved \(approved.name)."
            } catch is CancellationError {
                return
            } catch {
                failed = true
                message = error.localizedDescription
            }
        }
    }
}

/// What to do on a machine already on the account so that it lets this one in.
struct AccountApprovalRequestView: View {
    let title: String
    let request: AccountApprovalRequest
    /// The server that approved this Mac before, when there is one to name.
    let approver: String?
    let accountDirectory: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text("On \(approver ?? "the Mac or server that created your account"), which has to be on, "
                 + "approve “\(request.name)” with this request and code.")
                .font(Theme.Font.ui(12))
            copyable("Request", request.requestID)
            copyable("Code", request.code)
            Text("With MyTerm closed there, run this in its terminal and type the code:")
                .font(Theme.Font.ui(12))
                .foregroundStyle(Theme.textSecondary)
            if let appCommand { copyable("App", appCommand) }
            copyable("Server", "MyTermServerManager account approve \(request.requestID) --instance NAME")
        }
    }

    /// The same app on the other Mac keeps its server and account folder in the same places.
    private var appCommand: String? {
        guard let executable = CompanionHostModel.bundledServer(), let accountDirectory else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folder = accountDirectory.path.hasPrefix(home + "/")
            ? "$HOME" + accountDirectory.path.dropFirst(home.count) : accountDirectory.path
        return "\"\(executable.path)\" enrollment approve \"\(folder)\" \(request.requestID)"
    }

    private func copyable(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(Theme.Font.ui(12)).foregroundStyle(Theme.textSecondary)
            Text(value).font(Theme.Font.mono(12)).textSelection(.enabled)
            Spacer()
            Button("Copy", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
            .labelStyle(.iconOnly)
            .accessibilityLabel("Copy \(label.lowercased())")
        }
    }
}

/// Everyone approved on the account, with the server this Mac runs marked.
struct ServerAccountDevicesCard: View {
    let server: ServerAccountController
    @State private var deviceToRemove: ServerAccountDevice?

    var body: some View {
        SettingsCard("Account devices", insetRows: false) {
            if server.devices.isEmpty {
                Text("No devices to show")
                    .foregroundStyle(Theme.textSecondary)
                    .padding(16)
            }
            ForEach(server.devices) { device in
                HStack {
                    VStack(alignment: .leading) {
                        Text(device.name)
                        Text(device.current ? "This Mac's server" : device.kind == "server" ? "Server" : "Device")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    if !device.current {
                        Button("Remove", role: .destructive) { deviceToRemove = device }
                            .accessibilityLabel("Remove \(device.name)")
                    }
                }
                .padding(.vertical, 11)
                .padding(.horizontal, SettingsCard.rowInset)
                if device.id != server.devices.last?.id { SettingsRowDivider() }
            }
            if let error = server.devicesError {
                Text(error).font(Theme.Font.ui(12)).foregroundStyle(.red).padding(16)
            }
        }
        .task { await server.refreshDevices() }
        .confirmationDialog("Remove \(deviceToRemove?.name ?? "device")?", isPresented: Binding(
            get: { deviceToRemove != nil }, set: { if !$0 { deviceToRemove = nil } }
        ), presenting: deviceToRemove) { device in
            Button("Remove", role: .destructive) { Task { await server.remove(device) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It loses access to this account's servers and workspaces.")
        }
    }
}
