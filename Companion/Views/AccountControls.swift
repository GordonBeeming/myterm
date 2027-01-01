import MyTermCore
import MyTermRemote
import SwiftUI

/// What a name typed on this phone may be.
enum RenameRule {
    static let maximumBytes = 256

    static func isTooLong(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count > maximumBytes
    }

    static func accepts(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isTooLong(value)
    }
}

/// A tab waiting to be made once its server is known.
struct NewTabRequest: Equatable {
    let kind: RemoteTabKind
    let groupID: TabGroupID
    let workspaceID: WorkspaceID
    /// The side of the group a new pane goes on, or nil for a tab in the group.
    var splitEdge: PaneEdge?
    /// The tab comes with a workspace of its own, in this folder.
    var newWorkspace: NewWorkspace?

    struct NewWorkspace: Equatable {
        let folderID: WorkspaceFolderID?
    }

    /// The server to use without asking: the only one there is.
    static func automaticServer(among servers: [AccountLayout.Server]) -> String? {
        servers.count == 1 ? servers.first?.id : nil
    }
}

private struct ServerChooser: ViewModifier {
    @Binding var request: NewTabRequest?
    let account: AccountModel?
    let create: (NewTabRequest, String) -> Void

    private var servers: [AccountLayout.Server] { account?.servers ?? [] }

    func body(content: Content) -> some View {
        content
            .onChange(of: request) { _, value in
                guard let value, let only = NewTabRequest.automaticServer(among: servers) else { return }
                request = nil
                create(value, only)
            }
            .confirmationDialog("Choose a server", isPresented: Binding(
                get: { request != nil && NewTabRequest.automaticServer(among: servers) == nil },
                set: { if !$0 { request = nil } }
            ), titleVisibility: .visible, presenting: request) { value in
                ForEach(servers, id: \.id) { server in
                    Button(title(for: server)) {
                        request = nil
                        create(value, server.id)
                    }
                }
                Button("Cancel", role: .cancel) { request = nil }
            } message: { _ in
                if servers.isEmpty { Text(AccountWording.addAServer) }
            }
    }

    private func title(for server: AccountLayout.Server) -> String {
        if case .offline = account?.state(of: server.id) { return "\(server.name) (offline)" }
        return server.name
    }
}

extension View {
    /// Asks which server a new tab belongs on, only when there is more than one.
    func serverChooser(_ request: Binding<NewTabRequest?>, account: AccountModel?,
                       create: @escaping (NewTabRequest, String) -> Void) -> some View {
        modifier(ServerChooser(request: request, account: account, create: create))
    }

    /// Asks before stopping what is still running.
    func closeConfirmation(_ running: Binding<[String]?>, title: String,
                           confirm: @escaping () -> Void) -> some View {
        alert(title, isPresented: Binding(
            get: { running.wrappedValue != nil }, set: { if !$0 { running.wrappedValue = nil } }
        ), presenting: running.wrappedValue) { _ in
            Button("Close anyway", role: .destructive) { confirm() }
            Button("Cancel", role: .cancel) {}
        } message: { names in
            Text("These may still be running: \(names.joined(separator: ", ")). Closing stops them.")
        }
    }
}

enum AccountWording {
    static let addAServer = "Your account has no servers yet. Install MyTerm on a Mac and turn on account access, "
        + "or run myterm-server enrollment create-account on a server."
    static let signingIn = "Signing in brings your workspaces, and the servers they run on, to this device."
    static let approveThisPhone = "Approve this device from a device or server already on your account."
    static let upgrade = "This phone now signs in to your MyTerm account instead of pairing with one Mac, "
        + "so sign in once to see your workspaces."
}

extension AccountLayoutStore.Status {
    /// What to say above the workspaces, or nothing when they are current.
    var notice: String? {
        switch self {
        case .loading: "Loading your workspaces"
        case .synced, .empty: nil
        case let .offline(pendingEdits):
            pendingEdits
                ? "The relay can't be reached. Your changes are saved here and sync when it is back."
                : "The relay can't be reached. Showing the last workspaces seen."
        case .needsKey:
            "This phone needs the account's current layout key. Bring one of your servers online."
        case .readOnly: "These workspaces can be read but not changed from this phone."
        case .undecryptable: "These workspaces can't be read with this phone's key. Sign out and sign in again."
        case .signedOut: "This phone was signed out of the account. Sign in again in Settings."
        case let .failed(message): message
        }
    }
}
