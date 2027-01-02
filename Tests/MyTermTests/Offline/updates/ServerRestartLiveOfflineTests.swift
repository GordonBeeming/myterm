#if DEBUG
@testable import MyTerm
@testable import MyTermPlatform
import Darwin
import Foundation
import MyTermContinuity
import MyTermCore
import XCTest

/// Restarts a real server through the app's own model, with stand-in agents that report through the
/// real hook. Each agent comes back, or fails to, for a different reason.
@MainActor
final class ServerRestartLiveOfflineTests: XCTestCase {
    func testARestartNamesWhatBlocksItAndReportsWhichAgentsCameBack() async throws {
        guard let executable = ProcessInfo.processInfo.environment["MYTERM_TEST_RUST_RESTART_SERVER"] else {
            throw XCTSkip("Set MYTERM_TEST_RUST_RESTART_SERVER to a private Rust test server.")
        }
        let directory = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("mt-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
        let removed = directory.appendingPathComponent("removed", isDirectory: true)
        let selection = directory.appendingPathComponent("selection", isDirectory: true)
        let restore = selection.appendingPathComponent("restore-state", isDirectory: true)
        let bin = directory.appendingPathComponent("bin", isDirectory: true)
        for folder in [removed, bin] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        try installAgent(in: bin, hook: resources.appendingPathComponent("myterm-agent-hook"))

        // A login shell that finds only the stand-in, so a real agent is never started or resumed.
        try Data("export PATH='\(bin.path)':/usr/bin:/bin:/usr/sbin:/sbin\n".utf8)
            .write(to: directory.appendingPathComponent(".bash_profile"))
        let home = try XCTUnwrap(ProcessInfo.processInfo.environment["HOME"])
        setenv("HOME", directory.path, 1)
        defer { setenv("HOME", home, 1) }

        let socket = directory.appendingPathComponent("server.sock")
        // The session owner outlives this test's server and would hold an inherited pipe open.
        let log = directory.appendingPathComponent("server.log")
        XCTAssertTrue(files.createFile(atPath: log.path, contents: nil))
        let output = try FileHandle(forWritingTo: log)
        let launch: () throws -> Process = {
            let server = Process()
            server.executableURL = URL(fileURLWithPath: executable)
            server.arguments = [socket.path]
            server.environment = [
                "HOME": directory.path, "PATH": "\(bin.path):/usr/bin:/bin:/usr/sbin:/sbin",
                "TMPDIR": directory.path, "MYTERM_RESTORE_DIRECTORY": restore.path,
            ]
            server.standardOutput = FileHandle.nullDevice
            server.standardError = output
            try server.run()
            return server
        }
        var server = try launch()
        var ownerPid: UInt32?
        defer {
            // The server first, so it does not start another owner in place of the one stopped next.
            server.terminate()
            server.waitUntilExit()
            if let ownerPid { kill(pid_t(ownerPid), SIGTERM) }
            if let text = try? String(contentsOf: log, encoding: .utf8), !text.isEmpty { print("SERVER LOG: \(text)") }
        }
        try await until("the server opens its socket") { files.fileExists(atPath: socket.path) }

        let connect: @Sendable () throws -> LocalRustTerminalConnection = {
            let descriptor: Int32
            do { descriptor = try SessionHostSocket.connect(path: socket.path) }
            catch SessionHostError.system("connect", let code) where code == ENOENT || code == ECONNREFUSED {
                // As for the installed server, whose service is still registered while it restarts.
                throw LocalRustTerminalError.serviceNotListening("The test server is not running.")
            }
            do {
                return LocalRustTerminalConnection(
                    descriptor: descriptor, peerPID: UInt32(try SessionHostSocket.peerProcessID(descriptor)))
            } catch {
                close(descriptor)
                throw error
            }
        }
        let engine = LocalRustWorkspaceTerminalEngine(namespace: selection) { _ in try connect() }
        let restarter = LocalRustServerRestarter(connect: { try connect() })
        guard case .status(let first) = try await restarter.send(.status, ownerPid: nil) else {
            return XCTFail("The server must report its restart state")
        }
        ownerPid = first.ownerPid
        let suite = "restart-live-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let updates = UpdateController(defaults: defaults, configurationDirectory: noProfile(), serverRestarter: restarter,
                                       restartPollInterval: .milliseconds(200), restartResumeTimeout: 120)
        let model = try AppModel(applicationSupportDirectory: directory, terminalEngine: engine,
                                 browserLauncherURL: resources.appendingPathComponent("myterm-browser"),
                                 confirmClosingActiveProcesses: { _ in true },
                                 updates: updates)
        model.updateGlobalSettings {
            $0.newSessionWorkingDirectory = .custom(directory)
            $0.shell = .custom(path: "/bin/bash")
        }
        defer { model.detachTerminalSessions() }
        model.connectRestartReporting()

        let back = try await agent("claude busy \(UUID().uuidString.lowercased())", in: model)
        let gone = try await agent("cd '\(removed.path)' && claude idle \(UUID().uuidString.lowercased())", in: model)
        let unsaved = try await agent("claude idle", in: model)
        let refused = try await agent("claude idle \(UUID().uuidString.lowercased())", in: model)
        try await until("the app has saved the three sessions that can be resumed") {
            [back, gone, refused].allSatisfy { self.tab($0, in: model)?.terminalSession?.agentSession != nil }
        }
        let inventory = model.restartInventory()
        XCTAssertEqual(inventory.agents.count, 4)
        XCTAssertEqual(inventory.agents.first { $0.tab.tabID == unsaved }?.problem, .noSavedSession)
        XCTAssertNil(inventory.agents.first { $0.tab.tabID == back }?.problem)

        // The server has its own copy of the commands, saved a moment after the app's.
        try await until("the server knows how to resume the busy agent") {
            (try? files.subpathsOfDirectory(atPath: restore.path))?.isEmpty == false
        }
        try await Task.sleep(for: .seconds(2))

        guard case .status(let before) = try await restarter.send(.status, ownerPid: nil) else {
            return XCTFail("The server must report its restart state")
        }
        XCTAssertEqual(before.busy, 1)
        XCTAssertEqual(before.agents?.count, 1)
        XCTAssertEqual(before.agents?.first?.resumable, true)

        updates.beginLocalServerRestart()
        let restart = Task { await updates.confirmLocalServerRestart() }
        try await until("the wait names the busy agent") {
            updates.restartReport?.blockerRows.map(\.tab.tabID) == [back]
        }
        XCTAssertEqual(updates.restartReport?.blockerRows.first?.state, .working)
        XCTAssertEqual(updates.restartReport?.unidentifiedBlockers, 0)
        try files.removeItem(at: removed)
        let refusal = directory.appendingPathComponent("refuse-resume")
        let refusedSession = try XCTUnwrap(tab(refused, in: model)?.terminalSession?.agentSession?.sessionID)
        try Data(refusedSession.utf8).write(to: refusal)
        await updates.restartLocalServerNow()
        // The server exits for whatever runs it to start it again, as launchd does.
        try await until("the server exits to be restarted") { !server.isRunning }
        XCTAssertEqual(server.terminationStatus, 75)
        server = try launch()
        await restart.value
        try await until("every agent is accounted for", within: 90) { updates.restartReport?.isFinished == true }

        let report = try XCTUnwrap(updates.restartReport)
        print("RESTART RESULT: \(report.headline)")
        for row in report.resumeRows { print("RESTART ROW: \(row.state)") }
        guard case .status(let after) = try await restarter.send(.status, ownerPid: nil) else {
            return XCTFail("The new server must report its restart state")
        }
        ownerPid = after.ownerPid
        XCTAssertNotEqual(after.ownerPid, before.ownerPid)
        let states = Dictionary(uniqueKeysWithValues: report.resumeRows.map { ($0.tab.tabID, $0.state) })
        XCTAssertEqual(states[back], .back)
        XCTAssertEqual(states[unsaved], .problem(.noSavedSession))
        XCTAssertEqual(states[gone]?.isProblem, true)
        XCTAssertEqual(states[refused], .problem(.resumeFailed(.agentFailed)))
        XCTAssertEqual(report.headline, "1 of 4 agents are back")

        // Try Again, once what stopped the agent has been put right.
        let failed = try XCTUnwrap(report.resumeRows.first { $0.tab.tabID == refused })
        try await until("the tab can be tried again") { model.canRetryRestart(failed.tab) }
        try files.removeItem(at: refusal)
        model.retryRestart(failed.tab)
        try await until("the retried agent is back", within: 60) {
            updates.restartReport?.resumeRows.first { $0.tab.tabID == refused }?.state == .back
        }
        XCTAssertEqual(updates.restartReport?.headline, "2 of 4 agents are back")
    }

    /// `claude [busy|idle] [session]` starts one, and `claude --resume <session>` is what a restart runs.
    private func installAgent(in bin: URL, hook: URL) throws {
        let script = """
        #!/bin/bash
        activity=ready
        session=
        while [ $# -gt 0 ]; do
          case "$1" in
            busy) activity=working;;
            idle) activity=ready;;
            --resume) session=$2; shift
              [ "$(cat "$HOME/refuse-resume" 2>/dev/null)" != "$session" ] || exit 1;;
            *-*-*-*-*) session=$1;;
          esac
          shift
        done
        input="{\\"cwd\\":\\"$PWD\\"}"
        [ -z "$session" ] || input="{\\"session_id\\":\\"$session\\",\\"cwd\\":\\"$PWD\\"}"
        printf '%s' "$input" | /bin/sh '\(hook.path)' claude ready
        [ "$activity" = ready ] || printf '%s' "$input" | /bin/sh '\(hook.path)' claude "$activity"
        while :; do sleep 1; done

        """
        let agent = bin.appendingPathComponent("claude")
        try Data(script.utf8).write(to: agent)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: agent.path)
    }

    private func agent(_ command: String, in model: AppModel) async throws -> TabID {
        model.createTerminalTab()
        let tab = try XCTUnwrap(model.selectedWorkspace.selectedTab)
        let id = try XCTUnwrap(tab.terminalSession?.id)
        let session = try XCTUnwrap(model.terminalSession(for: id) as? SwiftTermTerminalSession)
        try await until("the terminal starts") { session.isRunning && !session.isStarting }
        try session.sendRemoteInput(Data("type claude\r".utf8), generation: session.remoteGeneration)
        try await until("the shell finds the stand-in agent") {
            session.contentSnapshot(maximumCharacters: 3_000).contains("claude is /private/tmp/mt-")
        }
        try session.sendRemoteInput(Data("\(command)\r".utf8), generation: session.remoteGeneration)
        do { try await until("the agent reports") { model.liveAgentTabs[tab.id] != nil } }
        catch {
            print("PANE: \(session.contentSnapshot(maximumCharacters: 3_000))")
            throw error
        }
        return tab.id
    }

    private func tab(_ id: TabID, in model: AppModel) -> Tab? {
        model.workspaces.flatMap(\.allTabs).first { $0.id == id }
    }

    private func until(_ description: String, within seconds: Int = 20, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            if ContinuousClock.now >= deadline {
                print("TIMED OUT: \(description)")
                throw TerminalSessionFailure(message: "Timed out waiting for \(description).")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
#endif
