import SwiftUI
import MyTermCore

/// A model-owned window keeps installation and a scheduled restart alive when other windows close.
struct UpdateDialog: View {
    let model: AppModel
    let close: () -> Void
    @State private var release: AppRelease?
    @State private var advanced = false
    /// Keeps the restart heading after the flow ends, so the result does not sit under "Check for
    /// updates". A new update check ends it.
    @State private var restartHeadingShown = false
    @State private var olderVersions: OlderVersionsModel

    init(model: AppModel, release: AppRelease?, close: @escaping () -> Void) {
        self.model = model
        self.close = close
        _release = State(initialValue: release)
        _olderVersions = State(initialValue: OlderVersionsModel(sources: model.olderVersionSources()))
    }

    private var updates: UpdateController { model.updates }
    private var installation: UpdateController.Installation { release.map { updates.installation(for: $0) } ?? .ready }
    private var isChecking: Bool { updates.status == .checking }
    private var restartInProgress: Bool { updates.serverRestartPhase != .idle }

    private var restartScreen: ServerRestartScreen? {
        switch updates.serverRestartPhase {
        case .confirming:
            return .confirming(updates.restartPreview, legacyOwner: updates.serverRestartLegacyOwner != nil,
                               probing: updates.serverRestartProbing)
        case .requesting:
            return .requesting
        case .idle, .waiting, .restarting, .resuming:
            guard let report = updates.restartReport else { return nil }
            return .report(report, reconnecting: updates.serverRestartReconnecting,
                           actionError: updates.serverRestartActionError,
                           actionInFlight: updates.serverRestartActionInFlight)
        }
    }

    private var restartActions: ServerRestartActions {
        ServerRestartActions(
            dismissConfirmation: { updates.dismissLocalServerRestartConfirmation() },
            confirm: { Task { await updates.confirmLocalServerRestart() } },
            cancelWait: { Task { await updates.cancelLocalServerRestart() } },
            restartNow: { Task { await updates.restartLocalServerNow() } },
            show: { model.showRestartTab($0) },
            canRetry: { model.canRetryRestart($0) },
            retry: { model.retryRestart($0) },
            retryServer: { updates.beginLocalServerRestart() },
            done: {
                updates.dismissRestartReport()
                restartHeadingShown = false
                close()
            },
            close: close
        )
    }

    private var closeDisabled: Bool {
        installation == .running || model.waitsToRestartAfterUpdate || updates.isPreparingRestart
    }

    var body: some View {
        Group {
            if let restartScreen {
                ServerRestartView(screen: restartScreen, actions: restartActions, closeDisabled: closeDisabled,
                                  olderVersions: olderVersions)
            } else {
                updateDetails
            }
        }
        .frame(minWidth: 568, minHeight: 300)
        .alert("Switch back to an earlier version?", isPresented: switchingBack) {
            Button("Cancel", role: .cancel) { updates.cancelSwitchBack() }
                .keyboardShortcut(.defaultAction)
            Button("Switch Back") { Task { await updates.confirmSwitchBack() } }
        } message: {
            Text(updates.pendingSwitchBack?.message ?? "")
        }
        .onAppear { if restartInProgress { restartHeadingShown = true } }
        .onChange(of: updates.serverRestartPhase) { _, phase in
            if phase != .idle { restartHeadingShown = true }
        }
        .onChange(of: updates.status) { _, status in
            if status == .checking { restartHeadingShown = false }
            guard installation != .running, !updates.canRestartAfterUpdate, !updates.isPreparingRestart else { return }
            switch status {
            case .available(let latest): release = latest
            case .upToDate: release = nil
            case .idle, .checking, .failed: break
            }
        }
    }

    private var switchingBack: Binding<Bool> {
        // A button answers it; the alert closing is not an answer of its own.
        Binding(get: { updates.pendingSwitchBack != nil }, set: { _ in })
    }

    private var updateDetails: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .firstTextBaseline) {
                    if restartHeadingShown {
                        Text("Restart the local server").font(.title2)
                    } else if let release {
                        Label("Update available — \(AppBuildDisplay.version(release.version.description, channel: release.channel))", systemImage: "arrow.down.circle")
                            .font(.title2)
                    } else if case .upToDate = updates.status {
                        Label("myterm is up to date", systemImage: "checkmark.circle")
                            .font(.title2)
                    } else {
                        Text("Check for updates").font(.title2)
                    }
                    Spacer()
                    if installation != .running, !updates.canRestartAfterUpdate, !updates.isPreparingRestart {
                        Button(isChecking ? "Checking…" : "Check Again") {
                            Task { await updates.check() }
                        }
                        .disabled(isChecking)
                        .fixedSize()
                    }
                }
                Text("You’re running \(AppBuildDisplay.installed(updates.currentVersion, channel: updates.installedChannel, build: Bundle.main.buildVersionString)).")
                    .foregroundStyle(.secondary)
                if case .failed(let reason) = updates.status {
                    Text(reason).foregroundStyle(.red).textSelection(.enabled)
                }

                if release != nil { releaseDetails }
                if let status = updates.serverUpdateStatus {
                    LabeledContent("Local server") { Text(status).textSelection(.enabled) }
                }
                if updates.canRetryServerUpdate {
                    Button("Retry Server Update") { Task { await updates.retryServerUpdate() } }
                }
                OlderVersionsView(model: olderVersions, show: model.showRestartTab)
                HStack {
                    if let release {
                        Link("Release Notes", destination: release.releaseURL)
                        if installation != .installed {
                            Button("Skip This Version") {
                                updates.skip(release)
                                close()
                            }
                            .disabled(installation == .running || isChecking)
                        }
                    }
                    Spacer()
                    Button(release == nil ? "Close" : "Later", action: close)
                        .keyboardShortcut(.cancelAction)
                        .disabled(closeDisabled)
                    if installation == .installed {
                        Button("Restart Now") { model.restartAfterUpdate() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(updates.isPreparingRestart)
                    } else if let release {
                        Button(installation == .ready ? "Update Now" : "Try Again") {
                            Task { await model.prepareUpdate(release) }
                        }
                        .keyboardShortcut(.defaultAction)
                        .disabled(isChecking || installation == .running || updates.serverActivationInFlight || (updates.needsStableConfigurationChoice && updates.stableConfigurationChoice == .restoreStable && !updates.hasStableConfiguration))
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var releaseDetails: some View {
        installationStatus
        if updates.isPreparingRestart { ProgressView("Verifying update before restart…") }

        if updates.needsStableConfigurationChoice {
            Picker("When returning to stable", selection: Binding(
                get: { updates.stableConfigurationChoice }, set: { updates.stableConfigurationChoice = $0 }
            )) {
                Text("Restore last stable configuration").tag(ChannelConfigurationStore.StableChoice.restoreStable)
                    .disabled(!updates.hasStableConfiguration)
                Text("Try current beta configuration").tag(ChannelConfigurationStore.StableChoice.tryBeta)
            }
            .disabled(installation == .running)
            if updates.hasStableConfiguration {
                Text("If stable cannot load the beta configuration, it restores your last stable snapshot and explains what happened. The beta configuration is preserved as a backup.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !updates.hasStableConfiguration {
                Text("This beta installation has no stable snapshot. The incoming stable app must be able to read the current configuration before installation; automatic fallback to a previous stable configuration is unavailable.")
                    .foregroundStyle(.orange)
            }
        }

        DisclosureGroup("Advanced", isExpanded: $advanced) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Restart when every hook-connected agent has finished its turn. Agents waiting for input keep the restart paused. Agents without hooks cannot report whether they’re idle.")
                    .font(.callout).foregroundStyle(.secondary)
                let count = model.updateRestartBlockingAgentCount
                Text("\(count) \(count == 1 ? "agent" : "agents") still working or waiting for input.")
                if let warning = model.updateRestartRecoveryWarning {
                    Text(warning).foregroundStyle(.orange)
                }
                if installation == .installed {
                    Button(model.waitsToRestartAfterUpdate ? "Cancel Scheduled Restart" : "Restart When Agents Are Idle") {
                        if model.waitsToRestartAfterUpdate { model.cancelUpdateRestart() }
                        else { model.waitToRestartAfterUpdate() }
                    }
                    .disabled(!model.waitsToRestartAfterUpdate && model.updateRestartRecoveryWarning != nil)
                }
                if !updates.installationOutput.isEmpty {
                    ScrollView {
                        Text(updates.installationOutput)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 180)
                    .padding(8)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    .accessibilityLabel("Update log")
                }
            }.padding(.top, 8)
        }
        if installation == .installed, let warning = model.updateRestartRecoveryWarning {
            Text(warning).font(.callout).foregroundStyle(.orange)
        }
        if let error = model.updateRestartError {
            Text(error).foregroundStyle(.red).textSelection(.enabled)
        }
        if installation != .installed, updates.canRestartAfterUpdate,
           let installed = updates.verifiedInstalledVersion {
            HStack {
                Text("Version \(AppBuildDisplay.version(installed.description, channel: updates.stagedUpdate?.channel ?? updates.installedChannel)) is ready to restart.").font(.callout)
                Button("Restart Installed Update") { model.restartAfterUpdate() }
            }
        }
    }

    @ViewBuilder private var installationStatus: some View {
        switch installation {
        case .ready:
            Text("Your workspace is saved before restart. Check the release notes for changes that affect running terminals.")
                .font(.callout)
        case .running:
            HStack {
                ProgressView().controlSize(.small)
                Text("Preparing update…")
            }
            Text(updates.installationOutput.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).last.map(String.init) ?? "Starting update…")
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        case .installed:
            Label("Update ready. Restart to finish.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            if model.waitsToRestartAfterUpdate {
                Text("Waiting for agents to finish. You can keep using myterm, cancel the scheduled restart, or restart now.")
            } else {
                Text("The verified update is applied after myterm quits.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        case .failed(let reason):
            Text(reason).foregroundStyle(.red).textSelection(.enabled)
        }
    }
}
