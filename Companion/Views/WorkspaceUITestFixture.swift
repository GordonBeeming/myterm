import MyTermCore
import MyTermRemote
import SwiftTerm
import SwiftUI

/// Workspace fixture for UI tests: three panes of two terminals each, focused on the last pane the
/// way a Mac would report it. It lets the compact pane switcher be driven on a simulator without a
/// paired Mac. Every identifier is fixed so a relaunch reads back what the previous run stored.
struct WorkspaceUITestFixture: View {
    static let workspace: RemoteWorkspaceItem = makeWorkspace(browserPane: nil, layout: nil)

    /// The same panes arranged in a split, which is the only thing that makes `usesWideLayout`
    /// true. The middle pane shows a browser rather than a terminal, because that is the shape a
    /// wide layout is actually used in and a terminal-only fixture never exercises a pane that
    /// resolves to no terminal route. The plain fixture keeps every pane a terminal so the compact
    /// switcher tests read the same panes they always did.
    static let splitWorkspace: RemoteWorkspaceItem = {
        let groups = makeGroups(browserPane: 1)
        return makeWorkspace(browserPane: 1, layout: .split(
            id: SplitNodeID(rawValue: fixtureUUID(0x70)),
            orientation: .horizontal,
            children: groups.map { .group($0.id) },
            weights: Array(repeating: 1.0 / Double(groups.count), count: groups.count)
        ))
    }()

    private static let demoTitles = [
        ["Build & tests", "Git status"],
        ["Service logs", "Health check"],
        ["Deploy", "Release notes"]
    ]
    private static let demoWorkspace = makeWorkspace(browserPane: nil, layout: splitWorkspace.layout,
                                                     title: "Atlas · Relay", tabTitles: demoTitles)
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
                let id = TabID(rawValue: fixtureUUID(0x20 + UInt8(pane * 2 + slot)))
                let title = tabTitles?[pane][slot] ?? "pane\(pane + 1)-\(slot == 0 ? "a" : "b")"
                guard pane == browserPane, slot == 0 else {
                    return RemoteTabProjection(
                        id: id, title: title, kind: .terminal,
                        terminalSessionID: TerminalSessionID(
                            rawValue: fixtureUUID(0x40 + UInt8(pane * 2 + slot)))
                    )
                }
                return RemoteTabProjection(id: id, title: title, kind: .browser,
                                           terminalSessionID: nil,
                                           browserURL: URL(string: "https://fixture.invalid/page"))
            }
            return RemoteTabGroupProjection(
                id: TabGroupID(rawValue: fixtureUUID(0x10 + UInt8(pane))),
                selectedTabID: tabs[0].id, tabs: tabs
            )
        }
    }

    private static func makeWorkspace(browserPane: Int?,
                                      layout: RemotePaneLayout?, title: String = "Fixture",
                                      tabTitles: [[String]]? = nil) -> RemoteWorkspaceItem {
        let groups = makeGroups(browserPane: browserPane, tabTitles: tabTitles)
        return RemoteWorkspaceItem(id: WorkspaceID(rawValue: fixtureUUID(1)), title: title,
                                   folderID: nil, isPinned: false, color: nil, emoji: nil,
                                   layout: layout, focusedGroupID: groups[2].id, groups: groups)
    }

    /// Built from bytes rather than a string so the fixture needs no failable parsing.
    static func fixtureUUID(_ byte: UInt8) -> UUID {
        UUID(uuid: (0x3b, 0x1f, 0x0e, 0x4c, 0x00, 0x00, 0x40, 0x00,
                    0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, byte))
    }

    private static let connectionID = SavedConnectionID(relayOrigin: "https://fixture.invalid",
                                                        accountID: fixtureUUID(2),
                                                        hostID: fixtureUUID(3))

    @State private var scene = SceneModel()
    /// Adds a conversation tab, a scripted conversation server and a stand-in for the Mac's commands.
    private var showsConversations: Bool {
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestWorkspaceConversations")
    }
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// The split variant goes through `WorkspaceDetail` rather than straight to the adaptive view,
    /// because the toolbar under test is split across both views and the regular-width controls
    /// live in the half the adaptive view does not own.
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
            if usesSplitLayout || showsConversations {
                WorkspaceDetail(scene: scene)
            } else {
                AdaptiveWorkspaceView(scene: scene, workspace: Self.workspace)
            }
        }
        .accessibilityIdentifier("workspace-fixture-root")
        .accessibilityValue(horizontalSizeClass == .regular ? "regular" : "compact")
        .task {
            // Routes only resolve against a selected connection; the fixture never reaches a relay.
            scene.selectedConnectionID = Self.connectionID
            guard usesSplitLayout || showsConversations else { return }
            var workspace = usesDemoContent ? Self.demoWorkspace : Self.splitWorkspace
            if usesDemoContent { scene.connectionPhase = .online }
            if showsConversations {
                do {
                    workspace = try await startConversations(in: workspace)
                } catch {
                    scene.errorMessage = error.localizedDescription
                }
            } else {
                scene.projection = RemoteWorkspaceProjection(folders: [], workspaces: [workspace])
            }
            scene.selectedWorkspaceID = workspace.id.rawValue
            for (paneIndex, group) in workspace.groups.enumerated() {
                for (tabIndex, tab) in group.tabs.enumerated() {
                    guard let sessionID = tab.terminalSessionID else { continue }
                    let route = TerminalRoute(connectionID: Self.connectionID,
                                              workspaceID: workspace.id.rawValue,
                                              groupID: group.id.rawValue, tabID: tab.id.rawValue,
                                              sessionID: sessionID.rawValue, title: tab.title)
                    let state = TerminalSurfaceState(route: route)
                    let isDeployment = showsDemoDeployment && paneIndex == 2 && tabIndex == 0
                    let lines = isDeployment ? Self.deploymentReport
                        : usesDemoContent ? Self.demoOutput[paneIndex][tabIndex] : []
                    do {
                        try await seedTerminal(state, lines: lines, isDeployment: isDeployment)
                    } catch {
                        state.recordRestoreFailure(error.localizedDescription)
                    }
                    scene.terminalStates[route.id] = state
                }
            }
        }
    }

    private func startConversations(in workspace: RemoteWorkspaceItem) async throws -> RemoteWorkspaceItem {
        #if DEBUG
        let server = try await ConversationUITestFixture.makeServer(
            serverID: SceneModel.macServerID(Self.connectionID))
        while server.conversations.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        guard let summary = server.conversations.first else { throw CocoaError(.fileNoSuchFile) }
        let tab = RemoteTabProjection(
            id: TabID(rawValue: Self.fixtureUUID(0x30)), title: "Conversation", kind: .conversation,
            terminalSessionID: nil,
            conversation: RemoteConversationProjection(conversationID: summary.id, agent: summary.agent,
                                                       baseFolder: summary.baseFolder, folder: summary.folder))
        let updated = workspace.replacingGroups(workspace.groups.enumerated().map { index, group in
            index == 0 ? RemoteTabGroupProjection(id: group.id, selectedTabID: tab.id, tabs: [tab] + group.tabs)
                : group
        })
        scene.adopt(server)
        scene.connectionPhase = .online
        await publish(updated)
        scene.commandOverride = { operation, metadata, payload in
            try await answer(operation, metadata: metadata, payload: payload)
        }
        return updated
        #else
        // The recorded conversation is only in debug builds.
        throw CocoaError(.featureUnsupported)
        #endif
    }

    private func publish(_ workspace: RemoteWorkspaceItem) async {
        let projection = RemoteWorkspaceProjection(folders: [], workspaces: [workspace],
                                                   offersConversations: true)
        scene.projection = projection
        await scene.applyConversations(in: projection)
    }

    /// Answers the two commands the conversation flows send, as the Mac would.
    private func answer(_ operation: CommandOperation, metadata: MessageMetadata,
                        payload: Data) async throws -> Data? {
        guard let workspace = scene.projection?.workspaces.first,
              let group = workspace.groups.first(where: { $0.id.rawValue == metadata.groupID }) else {
            throw RemoteCommandFailure(code: "wrong_target", message: "That pane has gone.", result: nil)
        }
        let tabs: [RemoteTabProjection]
        let result: Data
        switch operation {
        case .tabCreate:
            let kind = try JSONDecoder().decode(RemoteTabCreatePayload.self, from: payload).kind
            let id = UUID()
            let conversation = kind == .conversation
                ? RemoteConversationProjection(agent: .scripted, baseFolder: "/demo", folder: "/demo") : nil
            tabs = group.tabs + [RemoteTabProjection(
                id: TabID(rawValue: id), title: kind == .conversation ? "New conversation" : "New tab",
                kind: kind, terminalSessionID: nil, conversation: conversation)]
            result = try JSONEncoder().encode(RemoteIdentifierResult(id: id))
        case .conversationAttach:
            let attach = try JSONDecoder().decode(RemoteConversationAttachPayload.self, from: payload)
            let id = metadata.tabID.map(TabID.init(rawValue:)) ?? TabID()
            let tab = RemoteTabProjection(
                id: id, title: "Conversation", kind: .conversation, terminalSessionID: nil,
                conversation: RemoteConversationProjection(
                    conversationID: attach.conversationID, agent: .scripted, baseFolder: "/demo", folder: "/demo"))
            tabs = group.tabs.contains { $0.id == id }
                ? group.tabs.map { $0.id == id ? tab : $0 } : group.tabs + [tab]
            result = try JSONEncoder().encode(RemoteConversationAttachResult(
                workspaceID: workspace.id, groupID: group.id, tabID: id))
        default:
            throw RemoteCommandFailure(code: "unsupported_operation", message: "Not in the fixture.", result: nil)
        }
        await publish(workspace.replacingGroups(workspace.groups.map {
            $0.id == group.id ? RemoteTabGroupProjection(id: $0.id, selectedTabID: $0.selectedTabID, tabs: tabs) : $0
        }))
        return result
    }

    private func seedTerminal(_ state: TerminalSurfaceState, lines: [String], isDeployment: Bool) async throws {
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
        let metadata = MessageMetadata(hostID: state.route.hostID, runtimeID: Self.fixtureUUID(6),
                                       sessionID: state.route.sessionID)
        let chunk = CheckpointChunkParameters(transferID: UUID(), generation: Self.fixtureUUID(7),
                                              sequence: 0, chunkIndex: 0, chunkCount: 1,
                                              totalBytes: bytes.count, bytes: bytes)
        let assembler = CheckpointAssembler()
        guard let checkpoint = try await assembler.ingest(metadata: metadata, chunk: chunk) else {
            throw RemoteError.checkpointIncomplete
        }
        state.apply(checkpoint: checkpoint)
        let controller = showsDemoControl ? Self.fixtureUUID(8) : nil
        state.apply(control: ControlStateParameters(controllerConnectionID: controller,
                                                    leaseID: controller == nil ? nil : Self.fixtureUUID(9),
                                                    expiresAt: controller == nil ? nil : .distantFuture,
                                                    generation: chunk.generation, columns: columns, rows: rows),
                    ownConnectionID: controller)
    }
}

private extension RemoteWorkspaceItem {
    func replacingGroups(_ groups: [RemoteTabGroupProjection]) -> RemoteWorkspaceItem {
        RemoteWorkspaceItem(id: id, title: title, folderID: folderID, isPinned: isPinned, color: color,
                            emoji: emoji, layout: layout, focusedGroupID: focusedGroupID, groups: groups)
    }
}

private final class WorkspaceFixtureTerminalDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}
