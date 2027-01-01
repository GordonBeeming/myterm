import CryptoKit
import Foundation
import MyTermCore
import MyTermRemote
import Observation
import UIKit

/// Identifies one server of the signed-in account. Drafts, browser profiles and terminal surfaces
/// are all keyed on it.
struct ServerConnectionID: Hashable, Sendable {
    let relayOrigin: String
    let accountID: UUID
    let serverID: String

    var hostID: UUID { serverID.accountUUID }

    /// A stable string, for use as a dictionary key in stored preferences.
    var storageKey: String {
        "\(relayOrigin)|\(accountID.uuidString.lowercased())|\(hostID.uuidString.lowercased())"
    }
}

/// The workspace to show: repairing a selection closed elsewhere, and, where the
/// layout can afford it, filling an empty detail column.
enum WorkspaceAutoSelection {
    /// Keeps the current choice while it still exists, otherwise the one this device was last left
    /// on, otherwise the first — the same order `PaneSelectionStore` resolves a pane in.
    ///
    /// `opensWithoutAsking` is false where choosing a workspace means being taken into its
    /// terminal, which is the whole screen on a narrow layout: landing there on launch leaves no
    /// sign of which Mac or workspace is in front of you. Repairing a stale selection still
    /// happens either way, because being held in a workspace closed elsewhere is worse than
    /// being moved.
    static func choice(workspaces: [RemoteWorkspaceItem], current: UUID?, remembered: UUID?,
                       opensWithoutAsking: Bool) -> UUID? {
        guard !workspaces.isEmpty else { return nil }
        if let current, workspaces.contains(where: { $0.id.rawValue == current }) { return current }
        guard current != nil || opensWithoutAsking else { return nil }
        let match = workspaces.first { $0.id.rawValue == remembered }
        return (match ?? workspaces[0]).id.rawValue
    }
}

struct TerminalSurfaceID: Hashable, Sendable {
    let connection: ServerConnectionID
    let sessionID: UUID
}

struct TerminalRoute: Hashable, Identifiable, Sendable {
    let connectionID: ServerConnectionID
    let workspaceID: UUID
    let groupID: UUID
    let tabID: UUID
    let sessionID: UUID
    let title: String
    var hostID: UUID { connectionID.hostID }
    var serverID: String { connectionID.serverID }
    var id: TerminalSurfaceID { TerminalSurfaceID(connection: connectionID, sessionID: sessionID) }
}

struct BrowserRoute: Hashable, Identifiable, Sendable {
    let connectionID: ServerConnectionID
    let workspaceID: UUID
    let groupID: UUID
    let tabID: UUID
    let title: String
    let url: URL?
    var hostID: UUID { connectionID.hostID }
    var serverID: String { connectionID.serverID }
    var id: String { "\(connectionID.storageKey)|\(tabID)" }
}

enum CompanionRoute: Hashable {
    case terminal(TerminalRoute)
    case browser(BrowserRoute)
    case conversation(ConversationRoute)

    var tabID: UUID? {
        switch self {
        case .terminal(let route): route.tabID
        case .browser(let route): route.tabID
        case .conversation(let route): route.tabID
        }
    }
}

struct ServerFileRequest: Hashable, Identifiable, Sendable {
    let serverID: String
    let path: String
    var id: String { "\(serverID)|\(path)" }
}

enum CompanionSheet: Identifiable {
    case settings
    case workspaceActions(UUID)
    case folderActions(UUID)
    case terminalActions(TerminalRoute)
    case terminalComposer(TerminalRoute)
    case terminalImageUpload(TerminalRoute)
    case serverFile(ServerFileRequest)

    var id: String {
        switch self {
        case .settings: "settings"
        case .workspaceActions(let id): "workspace-\(id)"
        case .folderActions(let id): "folder-\(id)"
        case .terminalActions(let route): "terminal-\(route.id)"
        case .terminalComposer(let route): "composer-\(route.id)"
        case .terminalImageUpload(let route): "image-\(route.id)"
        case .serverFile(let request): "file-\(request.id)"
        }
    }
}

/// One terminal session being shown. `AccountTerminal` is the real one; tests stand in their own.
protocol TerminalChannel: Sendable {
    var events: AsyncStream<AccountTerminal.Event> { get }
    func acknowledgeCheckpoint(_ sequence: UInt64) async throws
    func setControl(_ take: Bool) async throws
    func sendInput(_ input: Data) async throws
    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) async throws
    func close() async
}

extension AccountTerminal: TerminalChannel {}
