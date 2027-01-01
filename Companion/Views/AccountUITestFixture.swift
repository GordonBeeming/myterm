import CryptoKit
import Foundation
import MyTermCore
import MyTermRemote
import SwiftTerm
import SwiftUI

/// A made-up account for UI tests: two servers and one workspace of three panes with two tabs each,
/// so the workspace screens can be driven on a simulator with no relay. Every identifier is fixed
/// so a relaunch reads back what the previous run stored.
enum AccountUITestFixture {
    /// Built from bytes rather than a string so the fixture needs no failable parsing.
    static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0x3b, 0x1f, 0x0e, 0x4c, 0x00, 0x00, 0x40, 0x00,
                    0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, byte))
    }

    static let workspaceID = WorkspaceID(rawValue: uuid(1))
    static let servers = [
        AccountLayout.Server(id: "fixture-studio", name: "Studio Mac", platform: "macos", signingKey: ""),
        AccountLayout.Server(id: "fixture-build", name: "Build box", platform: "linux", signingKey: ""),
    ]

    /// The middle pane's first tab is a browser in the split arrangement, which is the shape a wide
    /// layout is actually used in. The last pane runs on the second server.
    static func layout(split: Bool, demo: Bool = false) -> AccountLayout {
        let groups = (0..<3).map { pane in
            AccountLayout.Group(id: uuid(0x10 + UInt8(pane)).uuidString, tabs: (0..<2).map { slot in
                let title = demo ? demoTitles[pane][slot] : "pane\(pane + 1)-\(slot == 0 ? "a" : "b")"
                let browser = split && pane == 1 && slot == 0
                return AccountLayout.Tab(
                    id: uuid(0x20 + UInt8(pane * 2 + slot)).uuidString, title: demo && browser ? "Staging site" : title,
                    kind: browser ? .browser : .terminal, serverID: servers[pane == 2 ? 1 : 0].id,
                    sessionID: browser ? nil : uuid(0x40 + UInt8(pane * 2 + slot)).uuidString,
                    url: browser ? "https://fixture.invalid/page" : nil)
            })
        }
        let arrangement: AccountLayout.Node = split
            ? .split(id: uuid(0x70).uuidString, axis: .horizontal,
                     weights: Array(repeating: 1.0 / 3.0, count: 3), children: groups.map { .group($0.id) })
            : .group(groups[0].id)
        var main = AccountLayout.Workspace(id: workspaceID.rawValue.uuidString,
                                           title: demo ? "Atlas · Relay" : "Fixture",
                                           layout: arrangement, groups: groups)
        guard demo else { return AccountLayout(servers: servers, workspaces: [main]) }
        main.emoji = "\u{1F680}"
        main.color = WorkspaceColor.blue.rawValue
        main.isPinned = true
        main.order = 1
        let folders = [
            AccountLayout.Folder(id: uuid(0x80).uuidString, title: "Client sites",
                                 color: WorkspaceColor.green.rawValue, order: 1),
            AccountLayout.Folder(id: uuid(0x81).uuidString, title: "Tooling",
                                 color: WorkspaceColor.purple.rawValue, order: 2),
        ]
        let others: [(String, String, Int, Int)] = [
            ("Storefront", "\u{1F6CD}", 0, 0),
            ("Docs site", "\u{1F4DA}", 0, 1),
            ("Release scripts", "\u{1F9F0}", 1, 1),
        ]
        let rest = others.enumerated().map { index, value in
            let (title, emoji, folder, server) = value
            let group = uuid(0x90 + UInt8(index)).uuidString
            var workspace = AccountLayout.Workspace(
                id: uuid(0xa0 + UInt8(index)).uuidString, title: title, folderID: folders[folder].id,
                order: Double(index + 2), layout: .group(group),
                groups: [AccountLayout.Group(id: group, tabs: [AccountLayout.Tab(
                    id: uuid(0xb0 + UInt8(index)).uuidString, title: "Terminal", kind: .terminal,
                    serverID: servers[server].id, sessionID: uuid(0xc0 + UInt8(index)).uuidString)])])
            workspace.emoji = emoji
            return workspace
        }
        return AccountLayout(servers: servers, folders: folders, workspaces: [main] + rest)
    }

    static let demoTitles = [
        ["Build & tests", "Git status"],
        ["Service logs", "Health check"],
        ["Deploy", "Release notes"]
    ]
    @MainActor
    static func account(split: Bool = false, demo: Bool = false) -> AccountModel {
        let account = AccountModel(accountID: uuid(2), relayOrigin: "https://fixture.invalid")
        account.serverOverride = { _ in FixtureServer() }
        account.apply(layout: layout(split: split, demo: demo))
        for server in servers { account.apply(state: .online, for: server.id) }
        return account
    }

    private struct FixtureServer: AccountServing {
        func sessions() async throws -> [AccountSession] { [] }
        func launch(_ request: AccountLaunchRequest) async throws -> UUID { request.sessionID }
        func stop(session: UUID) async throws {}
    }
}

/// A terminal channel that only ever shows the screen the fixture put in it.
private struct FixtureTerminalChannel: TerminalChannel {
    var events: AsyncStream<AccountTerminal.Event> { AsyncStream { $0.finish() } }
    func acknowledgeCheckpoint(_ sequence: UInt64) async throws {}
    func setControl(_ take: Bool) async throws {}
    func sendInput(_ input: Data) async throws {}
    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) async throws {}
    func close() async {}
}

struct WorkspaceUITestFixture: View {
    private static let testNames = [
        "pairing", "session lookup", "read-only attach", "request control", "lease refresh",
        "release control", "terminal resize", "scrollback", "paste text", "input ordering",
        "reconnect", "restore session", "recover drafts", "retry input", "close tab",
        "clear lease", "change pane", "switch workspace", "relay timeout", "resume output"
    ]
    private static let demoOutput: [[[String]]] = [
        [
            ["swift test --filter RelayTests", "Building for debugging…", "Build complete! (1.42s)", ""]
                + testNames.map { "\u{001B}[32m✓\u{001B}[0m \($0)" } + ["", "20 tests passed"],
            ["git status --short", " M Src/Relay/Session.swift", " M Tests/RelayTests.swift"],
        ],
        [
            ["tail -f relay.log", "\u{001B}[36mINFO\u{001B}[0m  Relay listening on :8080",
             "\u{001B}[36mINFO\u{001B}[0m  Worker ready", "\u{001B}[36mINFO\u{001B}[0m  Session attached",
             ""] + (1...20).map { request in
                 let path = ["/healthz", "/readyz", "/metrics", "/sessions"][request % 4]
                 return "\u{001B}[32m200\u{001B}[0m GET \(path)  \(request % 4 + 1) ms"
             },
            ["curl -s localhost:8080/healthz", "{", "  \"status\": \"ok\",", "  \"relay\": \"staging\",",
             "  \"sessions\": 3,", "  \"ready\": true", "}"],
        ],
        [
            ["./deploy staging --dry-run", "✓ Build verified", "✓ Configuration validated", ""]
                + (1...18).map { "✓ Worker \($0) ready" }
                + ["", "✓ Health checks passed", "Staging is ready to deploy."],
            ["git log --oneline -4", "c461dba Improve reconnect handling",
             "2279a31 Keep terminal selection", "10a71fe Add health checks", "a6c512b Prepare staging build"],
        ],
    ]
    private static let deploymentReport = [
        "./deploy staging --status",
        "",
        "SERVICE          IMAGE                HEALTH      REPLICAS   ROLLOUT",
        "─────────────────────────────────────────────────────────────────────────",
        "relay            atlas/relay:1.14.0    healthy       3 / 3    complete",
        "directory        atlas/dir:1.14.0      healthy       2 / 2    complete",
        "worker           atlas/worker:1.14.0   healthy       6 / 6    complete",
        "metrics          atlas/metrics:0.8.2   healthy       2 / 2    complete",
        "gateway          atlas/gateway:1.9.0   healthy       3 / 3    complete",
        "",
        "✓ 16 replicas ready",
        "✓ No pending rollouts",
        "✓ All health checks passed",
    ]

    private static func makeGroups(browserPane: Int?, tabTitles: [[String]]? = nil) -> [RemoteTabGroupProjection] {
        (0..<3).map { pane -> RemoteTabGroupProjection in
            let tabs = (0..<2).map { slot -> RemoteTabProjection in
                let id = TabID(rawValue: AccountUITestFixture.uuid(0x20 + UInt8(pane * 2 + slot)))
                let title = tabTitles?[pane][slot] ?? "pane\(pane + 1)-\(slot == 0 ? "a" : "b")"
                guard pane == browserPane, slot == 0 else {
                    return RemoteTabProjection(
                        id: id, title: title, kind: .terminal,
                        terminalSessionID: TerminalSessionID(
                            rawValue: AccountUITestFixture.uuid(0x40 + UInt8(pane * 2 + slot)))
                    )
                }
                return RemoteTabProjection(id: id, title: title, kind: .browser,
                                           terminalSessionID: nil,
                                           browserURL: URL(string: "https://fixture.invalid/page"))
            }
            return RemoteTabGroupProjection(
                id: TabGroupID(rawValue: AccountUITestFixture.uuid(0x10 + UInt8(pane))),
                selectedTabID: tabs[0].id, tabs: tabs
            )
        }
    }


    @State private var scene = SceneModel()
    @State private var isReady = false
    /// Adds a conversation tab and a scripted conversation server.
    private var showsConversations: Bool {
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestWorkspaceConversations")
    }
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// The split variant goes through `WorkspaceDetail` rather than straight to the adaptive view,
    /// because the toolbar under test is split across both views.
    var usesSplitLayout = UITestConfiguration.showsSplitWorkspaceFixture
    private var usesDemoContent: Bool {
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestWorkspaceDemo")
    }
    private var showsDemoControl: Bool {
        usesDemoContent && ProcessInfo.processInfo.arguments.contains("-MyTermUITestWorkspaceDemoControl")
    }
    private var showsDemoDeployment: Bool {
        usesDemoContent && ProcessInfo.processInfo.arguments.contains("-MyTermUITestWorkspaceDemoDeployment")
    }

    var body: some View {
        NavigationStack {
            if isReady {
                if usesSplitLayout || showsConversations {
                    WorkspaceDetail(scene: scene)
                } else if let workspace = scene.projection?.workspaces.first {
                    AdaptiveWorkspaceView(scene: scene, workspace: workspace)
                }
            }
        }
        .accessibilityIdentifier("workspace-fixture-root")
        .accessibilityValue(horizontalSizeClass == .regular ? "regular" : "compact")
        .task {
            guard !isReady else { return }
            let account = AccountUITestFixture.account(split: usesSplitLayout, demo: usesDemoContent)
            scene.account = account
            scene.terminalOpener = { route in await open(route) }
            if showsConversations {
                do { try await startConversations(in: account) }
                catch { scene.errorMessage = error.localizedDescription }
            }
            scene.selectedWorkspaceID = AccountUITestFixture.workspaceID.rawValue
            isReady = true
        }
    }

    private func open(_ route: TerminalRoute) async -> SceneModel.OpenedTerminal {
        if let state = scene.terminalStates[route.id],
           let workspace = scene.account?.layout?.workspaces.first,
           let pane = workspace.groups.firstIndex(where: { $0.id.accountUUID == route.groupID }),
           let slot = workspace.groups[pane].tabs.firstIndex(where: { $0.id.accountUUID == route.tabID }) {
            let isDeployment = showsDemoDeployment && pane == 2 && slot == 0
            let lines = isDeployment ? Self.deploymentReport
                : usesDemoContent ? Self.demoOutput[pane][slot] : []
            do { try seedTerminal(state, lines: lines, isDeployment: isDeployment) }
            catch { state.recordRestoreFailure(error.localizedDescription) }
        }
        return SceneModel.OpenedTerminal(channel: FixtureTerminalChannel(), clientID: AccountUITestFixture.uuid(8))
    }

    private func startConversations(in account: AccountModel) async throws {
        #if DEBUG
        let server = try await ConversationUITestFixture.makeServer(serverID: AccountUITestFixture.servers[0].id)
        while server.conversations.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        guard let summary = server.conversations.first, var layout = account.layout else {
            throw CocoaError(.fileNoSuchFile)
        }
        layout.workspaces[0].groups[0].tabs.insert(AccountLayout.Tab(
            id: AccountUITestFixture.uuid(0x30).uuidString, title: "Conversation", kind: .conversation,
            serverID: server.serverID,
            conversation: AccountLayout.Conversation(id: summary.id, agent: summary.agent.value,
                                                     baseFolder: summary.baseFolder, folder: summary.folder)), at: 0)
        account.adopt(server)
        account.apply(layout: layout)
        #else
        // The recorded conversation is only in debug builds.
        throw CocoaError(.featureUnsupported)
        #endif
    }

    private func seedTerminal(_ state: TerminalSurfaceState, lines: [String], isDeployment: Bool) throws {
        let delegate = WorkspaceFixtureTerminalDelegate()
        let columns = isDeployment ? 82 : 36
        let rows = usesDemoContent ? 34 : 22
        let terminal = Terminal(delegate: delegate,
                                options: TerminalOptions(cols: columns, rows: rows, cursorStyle: .steadyBlock))
        if let command = lines.first {
            terminal.feed(text: "\u{001B}[1;36m$\u{001B}[0m \(command)\r\n")
            for line in lines.dropFirst() {
                terminal.feed(text: "\(line)\r\n")
            }
            terminal.feed(text: "\r\n\u{001B}[1;36m$\u{001B}[0m ")
            if showsDemoControl { terminal.feed(text: "git diff --stat") }
        }
        let bytes = try terminal.exportCheckpoint()
        state.lastPreviewText = terminal.tabPreviewText()
        state.authoritativeColumns = columns
        state.authoritativeRows = rows
        state.gridRevision += 1
        state.presentNativeCheckpoint(bytes, sequence: 0, generation: AccountUITestFixture.uuid(7))
        if showsDemoControl { state.beginNativeControlRequest(take: true) }
    }
}

private final class WorkspaceFixtureTerminalDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}
