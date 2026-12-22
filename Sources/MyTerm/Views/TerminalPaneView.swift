import MyTermCore
import MyTermPlatform
import SwiftUI

struct TerminalPaneView: View {
    @AppStorage(AppModel.reopenClosedItemsSettingKey) private var reopensClosedItems = false
    let model: AppModel
    let workspaceID: WorkspaceID
    let tabGroupID: TabGroupID
    let tab: MyTermCore.Tab
    let session: TerminalSession
    let closeLabel: String
    let isFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Above the terminal rather than over it, so a notice never hides the output it is about.
            if let notice = model.terminalNotices[session.id] {
                DismissibleBanner(
                    message: notice.message,
                    systemImage: notice.kind == .error ? "exclamationmark.triangle.fill" : "info.circle.fill",
                    tint: notice.kind == .error ? .red : .orange,
                    accessibilityPrefix: "Terminal \(paneTitle) \(notice.kind == .error ? "error" : "notice")",
                    dismissLabel: "Dismiss \(paneTitle) \(notice.kind == .error ? "error" : "notice")",
                    dismiss: { model.dismissTerminalNotice(sessionID: session.id) }
                )
            }
            #if DEBUG || MYTERM_RUST_WORKSPACES
            if let process = model.terminalSession(for: session.id) as? SwiftTermTerminalSession,
               let recovery = process.rustRecovery,
               let action = recovery.action {
                HStack(spacing: 12) {
                    Label(rustRecoveryStatus(action, waitingForServer: recovery.isWaitingForServer),
                          systemImage: action == .takeControl ? "eye" : "terminal")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button(rustActionTitle(action, waitingForServer: recovery.isWaitingForServer)) {
                        model.dismissTerminalNotice(sessionID: session.id)
                        process.performRustRecoveryAction()
                    }
                    .disabled(recovery.isHeldByClose)
                    .accessibilityIdentifier("terminal-rust-recovery")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.bar)
                Divider()
            }
            #endif
            terminal
        }
    }

    private var terminal: some View {
        ZStack(alignment: .topTrailing) {
            if let process = model.terminalSession(for: session.id) {
                TerminalSessionView(
                    session: process,
                    isActive: isFocused,
                    onFocused: {
                        model.terminalDidBecomeFirstResponder(
                            workspaceID: workspaceID,
                            tabGroupID: tabGroupID,
                            tabID: tab.id,
                            sessionID: session.id
                        )
                    },
                    undoManager: reopensClosedItems ? model.closeUndoManager : nil
                )
                .accessibilityLabel("Terminal pane \(paneTitle), \(isFocused ? "active" : "inactive")")
            } else {
                ContentUnavailableView("Terminal unavailable", systemImage: "terminal")
            }

            PaneActionsMenu(
                select: select,
                split: { model.splitFocusedTerminal(orientation: $0) },
                close: model.closeFocusedPaneOrTab,
                closeLabel: closeLabel,
                paneTitle: paneTitle,
                isActive: isFocused
            )
            .padding(6)
        }
    }

    #if DEBUG || MYTERM_RUST_WORKSPACES
    private func rustRecoveryStatus(_ action: LocalRustWorkspaceRecovery.Action, waitingForServer: Bool) -> String {
        switch action {
        case .reattach where waitingForServer: "Waiting for the MyTerm server. This pane reconnects when it's back."
        case .reattach: "Saved shell disconnected"
        case .startNewShell: "Saved shell unavailable"
        case .retryStartup: "Terminal startup needs attention"
        case .takeControl: "View only. Requesting control switches input and resizing to this Mac."
        }
    }

    private func rustActionTitle(_ action: LocalRustWorkspaceRecovery.Action, waitingForServer: Bool) -> String {
        switch action {
        case .reattach where waitingForServer: "Reconnect Now"
        case .reattach: "Reconnect"
        case .startNewShell: "Start New Shell"
        case .retryStartup: "Retry Terminal Startup"
        case .takeControl: "Request control"
        }
    }
    #endif

    private func select() {
        model.selectTab(tab.id, in: tabGroupID)
    }

    private var paneTitle: String { tab.customTitle ?? tab.automaticDisplayTitle }
}
