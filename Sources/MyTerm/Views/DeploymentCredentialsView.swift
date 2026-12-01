import AppKit
import MyTermRemote
import MyTermUI
import SwiftUI
import UniformTypeIdentifiers

struct DeploymentCredentialsView: View {
    let companion: CompanionHostModel
    let reference: CompanionAuthReference

    @State private var account: DeploymentCredentialAccount?
    @State private var latestRefreshID: UUID?
    @State private var lifetimeDays = "30"
    @State private var isBusy = false
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var exportNotice: String?
    @State private var pendingRevocation: EnrollmentCredentialSummary?
    @State private var unconfirmedExportID: String?
    @State private var visibleCount = 10

    private var lifetimeSeconds: Int64? {
        guard let days = Int64(lifetimeDays), days > 0 else { return nil }
        let (seconds, overflow) = days.multipliedReportingOverflow(by: 86_400)
        return overflow ? nil : seconds
    }

    var body: some View {
        SettingsCard("Deployment credentials") {
            if let account {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Prepare MyTerm servers for unattended deployment. Keep each credential file in your deployment secret store.")
                        .foregroundStyle(Theme.textSecondary)
                    Text("Account anchor")
                    Text(account.anchor)
                        .font(Theme.Font.mono(11))
                        .textSelection(.enabled)
                }
                credentialForm
                credentialList(account.credentials)
            } else if loadError == nil {
                ProgressView("Loading deployment credentials…")
            }

            if let loadError {
                HStack {
                    Text(loadError).foregroundStyle(.red)
                    Spacer()
                    Button("Retry") { Task { await refresh() } }
                        .disabled(isBusy)
                }
            }

            if let actionError {
                Text(actionError).foregroundStyle(.red)
            } else if let exportNotice {
                Text(exportNotice).foregroundStyle(Theme.textSecondary)
            }
        }
        .task {
            while !Task.isCancelled {
                if !isBusy { await refresh() }
                do { try await Task.sleep(for: .seconds(60)) }
                catch { return }
            }
        }
        .alert("Revoke deployment credential?", isPresented: Binding(
            get: { pendingRevocation != nil },
            set: { if !$0 { pendingRevocation = nil } }
        ), presenting: pendingRevocation) { summary in
            Button("Revoke Credential", role: .destructive) { revoke(summary.credential.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This stops future enrollments using this credential once the revocation is received. Servers already admitted to the account keep their access.")
        }
    }

    private var credentialForm: some View {
        HStack {
            LabeledContent("Valid for") {
                HStack(spacing: 6) {
                    TextField("Days", text: $lifetimeDays)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 56)
                    Text("days")
                }
            }
            Spacer()
            Button("Create and Export…") {
                guard let lifetimeSeconds else { return }
                export(lifetimeSeconds: lifetimeSeconds)
            }
            .disabled(isBusy || loadError != nil || lifetimeSeconds == nil)
        }
    }

    private func credentialList(_ credentials: [EnrollmentCredentialSummary]) -> some View {
        let ordered = credentials.sorted {
            if $0.credential.id == unconfirmedExportID { return $1.credential.id != unconfirmedExportID }
            if $1.credential.id == unconfirmedExportID { return false }
            if $0.revoked != $1.revoked { return !$0.revoked }
            let lhsExpired = $0.expiration == .expired
            let rhsExpired = $1.expiration == .expired
            if lhsExpired != rhsExpired { return !lhsExpired }
            if $0.credential.expiresAt != $1.credential.expiresAt {
                return $0.credential.expiresAt < $1.credential.expiresAt
            }
            return $0.credential.id < $1.credential.id
        }
        return VStack(alignment: .leading, spacing: 10) {
            if ordered.isEmpty {
                Text("No deployment credentials").foregroundStyle(Theme.textSecondary)
            }
            ForEach(ordered.prefix(visibleCount), id: \.credential.id) { summary in
                credentialRow(summary)
            }
            if ordered.count > visibleCount {
                Button("Show More Credentials") { visibleCount += 10 }
            }
        }
    }

    private func credentialRow(_ summary: EnrollmentCredentialSummary) -> some View {
        let id = String(summary.credential.id.prefix(12))
        return HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(id).font(Theme.Font.mono(11))
                Text(status(for: summary))
                Text(Date(timeIntervalSince1970: TimeInterval(summary.credential.expiresAt))
                    .formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button("Revoke", role: .destructive) { pendingRevocation = summary }
                .disabled(summary.revoked || isBusy || loadError != nil)
                .accessibilityLabel("Revoke credential \(id)")
        }
        .padding(.vertical, 4)
    }

    private func status(for summary: EnrollmentCredentialSummary) -> String {
        if summary.revoked { return "Revoked" }
        return switch summary.expiration {
        case .active: "Active"
        case .expiresWithinSevenDays: "Expires within 7 days"
        case .expiresWithinOneDay: "Expires within 1 day"
        case .expired: "Expired"
        }
    }

    private func refresh() async {
        guard !Task.isCancelled else { return }
        let refreshID = UUID()
        latestRefreshID = refreshID
        do {
            let latest = try await companion.deploymentCredentials(for: reference)
            guard !Task.isCancelled, latestRefreshID == refreshID else { return }
            account = latest
            loadError = nil
        } catch {
            guard !Task.isCancelled, latestRefreshID == refreshID else { return }
            loadError = error.localizedDescription
        }
    }

    private func export(lifetimeSeconds: Int64) {
        guard !isBusy else { return }
        isBusy = true
        Task {
            defer { isBusy = false }
            guard let destination = await chooseDestination() else { return }
            actionError = nil
            exportNotice = nil
            unconfirmedExportID = nil
            do {
                let credential = try await companion.exportDeploymentCredential(
                    for: reference, lifetimeSeconds: lifetimeSeconds, destination: destination
                )
                exportNotice = "Exported credential \(credential.id.prefix(12))."
            } catch let error as AccountEnrollmentError {
                switch error {
                case .deploymentFileNotConfirmed(let id), .deploymentExportUncertain(let id),
                     .deploymentExportRefreshFailed(let id):
                    unconfirmedExportID = id
                    actionError = error.localizedDescription
                case .deploymentDestinationExists, .deploymentDestinationUnavailable:
                    actionError = error.localizedDescription
                default:
                    actionError = "MyTerm couldn’t start the export. Check the destination before trying again."
                }
            } catch {
                actionError = "MyTerm couldn’t confirm the export. Check the destination and this list before trying again. Revoke any newly issued credential you won’t use."
            }
            await refresh()
        }
    }

    private func revoke(_ id: String) {
        guard !isBusy else { return }
        isBusy = true
        actionError = nil
        exportNotice = nil
        Task {
            defer { isBusy = false }
            do {
                try await companion.revokeDeploymentCredential(id, for: reference)
                if unconfirmedExportID == id { unconfirmedExportID = nil }
            } catch let error as AccountEnrollmentError {
                actionError = error.localizedDescription
            } catch {
                actionError = "MyTerm couldn’t confirm the revocation. Refresh the list before trying again."
            }
            await refresh()
        }
    }

    private func chooseDestination() async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "myterm-deployment-\(UUID().uuidString.prefix(8).lowercased()).json"
        panel.prompt = "Create and Export"
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        return response == .OK ? panel.url : nil
    }
}
