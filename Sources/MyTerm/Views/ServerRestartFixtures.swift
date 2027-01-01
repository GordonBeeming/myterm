#if DEBUG
import Foundation
import MyTermCore

/// Every state of the restart window with placeholder names, for screenshots and tests.
enum ServerRestartFixtures {
    static func screens(now: Date = Date()) -> [(name: String, screen: ServerRestartScreen)] {
        let inventory = inventory(now: now)
        var waiting = RestartReport(inventory: inventory, now: now)
        let sessions = inventory.agents.compactMap(\.tab.serverSession)
        waiting.recordWaiting(blockingCount: 4, blockers: [
            ServerRestartAgent(session: sessions[0], activity: .working, forSeconds: 240, quietSeconds: 2, resumable: true),
            ServerRestartAgent(session: sessions[1], activity: .awaitingInput, forSeconds: 720, quietSeconds: 700, resumable: true),
            ServerRestartAgent(session: sessions[2], activity: .working, forSeconds: 300_000, quietSeconds: 259_200, resumable: true),
        ], now: now)

        var restarting = waiting
        restarting.beginRestarting(at: now)

        var resuming = restarting
        resuming.beginResuming(at: now)
        resuming.recordResumes([
            ServerRestartResume(session: sessions[0], state: .back),
            ServerRestartResume(session: sessions[1], state: .resuming),
            ServerRestartResume(session: sessions[2], state: .waitingForNetwork),
            ServerRestartResume(session: sessions[4], state: .failed, reason: .folderMissing),
        ], live: [], now: now)

        var problems = restarting
        problems.beginResuming(at: now)
        problems.recordResumes([
            ServerRestartResume(session: sessions[0], state: .back, notKept: ["permissionMode"]),
            ServerRestartResume(session: sessions[1], state: .back),
            ServerRestartResume(session: sessions[2], state: .back),
            ServerRestartResume(session: sessions[4], state: .failed, reason: .folderMissing),
        ], live: [], now: now.addingTimeInterval(RestartReport.resumeTimeout))

        var allBack = restarting
        allBack.beginResuming(at: now)
        allBack.recordResumes(sessions.map { ServerRestartResume(session: $0, state: .back) },
                              live: Set(inventory.agents.map(\.tab.tabID)), now: now)

        var failed = restarting
        failed.serverFailed("The local server did not come back after restarting.")

        return [
            ("1-confirming", .confirming(inventory, legacyOwner: false, probing: false)),
            ("2-waiting", .report(waiting, reconnecting: false, actionError: nil, actionInFlight: false)),
            ("3-restarting", .report(restarting, reconnecting: false, actionError: nil, actionInFlight: false)),
            ("4-resuming", .report(resuming, reconnecting: false, actionError: nil, actionInFlight: false)),
            ("5-all-back", .report(allBack, reconnecting: false, actionError: nil, actionInFlight: false)),
            ("6-problems", .report(problems, reconnecting: false, actionError: nil, actionInFlight: false)),
            ("7-server-failed", .report(failed, reconnecting: false, actionError: nil, actionInFlight: false)),
        ]
    }

    private static func inventory(now: Date) -> RestartInventory {
        func tab(_ workspace: String, _ name: String) -> RestartTabRef {
            RestartTabRef(workspaceID: WorkspaceID(rawValue: UUID()), tabID: TabID(rawValue: UUID()),
                          workspaceName: workspace, tabName: name, serverSession: UUID())
        }
        func agent(_ workspace: String, _ name: String, _ identity: AgentIdentity,
                   problem: RestartResumeProblem? = nil) -> RestartExpectedAgent {
            RestartExpectedAgent(tab: tab(workspace, name), agent: identity, problem: problem)
        }
        return RestartInventory(agents: [
            agent("storefront", "checkout", .claude),
            agent("api", "migrations", .codex),
            agent("docs", "sandbox", .claude),
            agent("game", "prototype", .codex, problem: .noSavedSession),
            agent("api", "worker with a very long tab name that has to be truncated somewhere", .claude),
        ], connecting: [tab("tools", "logs")])
    }

    /// Every state of the list of what is still on an earlier version.
    @MainActor
    static func olderVersions() -> [(name: String, model: OlderVersionsModel)] {
        let codes = ["working", "awaitingInput", "programRunning", "backgroundJobs", "recentInput", "inputUnknown",
                     "notResumable", "screenIncomplete", "folderMissing", "noRoom", "lowSpace", "clientConnected",
                     "stopping", "supervised", "unknown", "aCodeFromLater", nil]
        func model(_ held: [ServerHeldSession]?, conversations: [ConversationSummary] = [],
                   refusing: String? = nil) -> OlderVersionsModel {
            var tabs: [OlderVersionRow.Target: RestartTabRef] = [:]
            for (index, session) in (held ?? []).enumerated() where index % 5 != 4 {
                tabs[.terminal(session.session)] = RestartTabRef(
                    workspaceID: WorkspaceID(), tabID: TabID(), workspaceName: "storefront",
                    tabName: "tab \(index + 1)", serverSession: session.session)
            }
            return OlderVersionsModel(sources: .init(
                status: { ServerRestartStatus(state: .none, busy: 0, held: held) },
                conversations: { conversations },
                tabs: { tabs },
                move: { _ in
                    let sessions: [ServerMoveAnswer.Entry] = refusing.map {
                        [ServerMoveAnswer.Entry(id: "refused", staying: $0)]
                    } ?? []
                    return ServerMoveAnswer(sessions: sessions)
                }))
        }
        func session(_ code: String?) -> ServerHeldSession {
            ServerHeldSession(session: UUID(), heldBy: "1.9.38", staying: code)
        }
        let conversation = ConversationSummary(
            id: "conversation-a", title: "Checkout flow", agent: .claude, baseFolder: "/tmp/storefront",
            folder: "/tmp/storefront", updatedAt: "2027-01-01T00:00:00Z", heldBy: "1.9.38", staying: "awaitingInput")
        return [
            ("older-every-reason", model(codes.map(session), conversations: [conversation])),
            ("older-none", model([])),
            ("older-no-list", model(nil)),
            ("older-forty", model((0..<40).map { session($0.isMultiple(of: 2) ? "inputUnknown" : "working") })),
            ("older-refused", model([session("inputUnknown")], refusing: "programRunning")),
        ]
    }
}
#endif
