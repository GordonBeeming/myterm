#if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK
import Foundation
import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTerm

private final class MemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

/// A second Mac signing in to an account that exists: two app models with their own folders and
/// secrets, two real servers, and the relay running on this computer. No window is opened.
/// Run through script/test_two_mac_end_to_end.sh.
@MainActor
final class AccountTwoMacOfflineTests: XCTestCase {
    private var machines: [Machine] = []
    private var processes: [Process] = []

    override func tearDown() async throws {
        if (testRun?.failureCount ?? 0) > 0 {
            for machine in machines {
                let log = try? String(contentsOf: machine.folder.appending(path: "server.log"), encoding: .utf8)
                print("--- \(machine.folder.lastPathComponent) server.log\n\(log?.suffix(3_000) ?? "unreadable")")
            }
        }
        for machine in machines { machine.quit() }
        for process in processes where process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    func testASecondMacJoinsAfterBeingInterruptedAtEachStep() async throws {
        let run = try Run()
        TestRelayHook.installOrExit(environment: run.relayEnvironment)
        let first = try machine("a", run)
        let second = try machine("b", run)

        first.open()
        first.app.createWorkspace()
        let firstWorkspace = first.app.store.selectedWorkspaceID
        first.host.signIn(relayAddress: run.relayOrigin, registerWorkerAccount: true)
        try await wait("the first Mac is connected") {
            first.host.status == .connected && first.serverID != nil && first.app.accountWorkspaces != nil
        }
        XCTAssertFalse(first.host.isJoinedMac)
        if run.approvesWithServerCommand {
            // From here until the second Mac is on the account, only the first Mac's server runs.
            await first.app.accountWorkspaces?.sync()
            first.quit()
        }

        // Given up while the app waits for approval: nothing is saved and nothing was admitted.
        second.open()
        second.host.signIn(relayAddress: run.relayOrigin)
        try await wait("the app asks for approval") { second.host.approvalRequest != nil }
        let abandoned = try XCTUnwrap(second.host.approvalRequest)
        second.host.cancelSignIn()
        XCTAssertNil(second.host.approvalRequest)

        second.host.signIn(relayAddress: run.relayOrigin)
        try await wait("the app asks again") { second.host.approvalRequest != nil }
        let appRequest = try XCTUnwrap(second.host.approvalRequest)
        XCTAssertNotEqual(appRequest.requestID, abandoned.requestID)
        XCTAssertEqual(appRequest.name, "Test Mac (app)")
        let approvedApp = try await approve(appRequest, on: first, run)
        XCTAssertEqual(approvedApp.name, "Test Mac (app)")

        // Quit while the server waits for its own approval.
        try await wait("the server asks for approval") { second.serverRequest != nil }
        second.quit()

        // The launch after finds the app on the account and its server not, and opens no browser.
        second.open()
        second.host.startIfEnabled()
        try await wait("the launch says the server has not joined") { second.controller.enrollment == .needsJoin }
        XCTAssertTrue(second.host.isJoinedMac)
        XCTAssertNil(second.host.approvalRequest)

        second.host.signIn()
        try await wait("the server asks again") { second.serverRequest != nil }
        XCTAssertNil(second.host.approvalRequest, "The app was already approved")
        let serverRequest = try XCTUnwrap(second.serverRequest)
        XCTAssertEqual(serverRequest.name, "Test Mac (server)")
        let approvedServer = try await approve(serverRequest, on: first, run)
        XCTAssertEqual(approvedServer.name, "Test Mac (server)")

        try await wait("the second Mac is connected") {
            second.host.status == .connected && second.serverID != nil
        }
        let firstServer = try XCTUnwrap(first.serverID)
        let secondServer = try XCTUnwrap(second.serverID)
        XCTAssertNotEqual(firstServer, secondServer)
        try await wait("the first Mac's workspace arrives") {
            second.app.workspaces.contains { $0.id == firstWorkspace }
        }
        XCTAssertEqual(second.app.remotePanes.localServerID, secondServer)
        try await wait("the first server is listed") {
            second.app.remotePanes.otherServers.contains { $0.id == firstServer }
        }

        // A shell on each Mac's server, started and stopped from the other Mac over the relay.
        try await startsAndStopsAShell(on: firstServer, from: second)
        if run.approvesWithServerCommand {
            first.open()
            first.host.startIfEnabled()
            try await wait("the first Mac is back") {
                first.host.status == .connected && first.app.accountWorkspaces != nil
            }
        }
        try await wait("the second server is listed") {
            first.app.remotePanes.otherServers.contains { $0.id == secondServer }
        }
        try await startsAndStopsAShell(on: secondServer, from: first)

        // Edits made on both sides while the second Mac is disconnected meet when it connects.
        second.host.disconnect()
        XCTAssertNil(second.app.accountWorkspaces)
        XCTAssertEqual(second.host.status, .disconnected)
        second.app.createWorkspace()
        let madeAway = second.app.store.selectedWorkspaceID
        second.app.renameWorkspace(firstWorkspace, title: "Renamed while away")
        first.app.createWorkspace()
        let madeMeanwhile = first.app.store.selectedWorkspaceID
        await first.app.accountWorkspaces?.sync()
        XCTAssertFalse(second.app.workspaces.contains { $0.id == madeMeanwhile })
        second.host.connect()
        try await wait("the second Mac's edits arrive on the first") {
            first.app.workspaces.contains { $0.id == madeAway }
                && first.app.workspaces.first { $0.id == firstWorkspace }?.title == "Renamed while away"
        }
        try await wait("the first Mac's edit arrives on the second") {
            second.app.workspaces.contains { $0.id == madeMeanwhile }
        }

        // Launched again with everything in place, and signed in again: neither asks for anything.
        second.quit()
        second.open()
        second.host.startIfEnabled()
        try await wait("a later launch connects") { second.host.status == .connected }
        XCTAssertNil(second.serverRequest)
        XCTAssertNil(second.host.approvalRequest)
        second.host.signIn()
        try await wait("signing in again connects") { !second.host.isSigningIn && second.host.status == .connected }
        XCTAssertNil(second.serverRequest)
        XCTAssertEqual(second.serverID, secondServer)

        // The first Mac's app holds the account through its server, so it is not listed apart.
        await first.controller.refreshDevices()
        XCTAssertEqual(first.controller.devices.map(\.name).sorted(),
                       ["Test Mac", "Test Mac (app)", "Test Mac (server)"],
                       "One entry for each part that joined, and nothing left over from the attempts given up")
    }

    // MARK: -

    /// On the first Mac: in its Settings, or with its server's own command while no app runs.
    private func approve(_ request: AccountApprovalRequest, on first: Machine,
                         _ run: Run) async throws -> ServerAccountApproval {
        guard run.approvesWithServerCommand else {
            return try await first.controller.approve(requestID: request.requestID, code: request.code)
        }
        let program = first.program
        let command = ServerAccountProcess(accountDirectory: first.folder.appending(path: "srv/server-account"),
                                           executable: { program })
        let output = try await command.run("approve", arguments: [request.requestID],
                                           input: Data((request.code + "\n").utf8), timeout: .seconds(120))
        return try JSONDecoder().decode(ServerAccountApproval.self, from: output)
    }

    private func startsAndStopsAShell(on serverID: String, from machine: Machine) async throws {
        var started: UUID?
        var lastFailure = "none"
        for _ in 0..<60 where started == nil {
            do { started = try await machine.app.remotePanes.launch(on: serverID, directory: nil, history: nil) }
            catch {
                lastFailure = error.localizedDescription
                try await Task.sleep(for: .seconds(1))
            }
        }
        let session = try XCTUnwrap(started, "No shell started over the relay: \(lastFailure)")
        let listed = try await XCTUnwrap(machine.app.remotePanes.server(serverID).client).sessions()
        XCTAssertTrue(listed.contains { UUID(uuidString: $0.id) == session })
        try await machine.app.remotePanes.stop(session: session, on: serverID)
    }

    private struct Run {
        let root: URL
        let server: URL
        let relayOrigin: String
        let relayEnvironment: [String: String]
        let approvesWithServerCommand: Bool

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            guard let settingsPath = environment["E2E_TWO_MAC_RELAY"], let root = environment["E2E_TWO_MAC_ROOT"],
                  let server = environment["E2E_TWO_MAC_SERVER"] else {
                throw XCTSkip("Run through script/test_two_mac_end_to_end.sh")
            }
            struct Settings: Decodable {
                let relayOrigin: String
                let signIn: String
                let serverEnvironment: [String: String]
            }
            let settings = try JSONDecoder().decode(Settings.self,
                                                    from: Data(contentsOf: URL(filePath: settingsPath)))
            self.root = URL(filePath: root, directoryHint: .isDirectory)
            self.server = URL(filePath: server)
            approvesWithServerCommand = environment["E2E_TWO_MAC_APPROVE"] == "server-command"
            relayOrigin = settings.relayOrigin
            var relayEnvironment = settings.serverEnvironment
            relayEnvironment["MYTERM_TEST_RELAY_SIGNIN"] = settings.signIn
            self.relayEnvironment = relayEnvironment
        }
    }

    /// One Mac: its folders, its secrets, and the app as it is each time it is launched.
    @MainActor
    private final class Machine {
        let folder: URL
        let program: URL
        private let secrets = MemorySecrets()
        private let suite = "two-mac.\(UUID().uuidString)"
        private var current: (app: AppModel, controller: ServerAccountController, host: CompanionHostModel)?

        init(folder: URL, program: URL) {
            self.folder = folder
            self.program = program
        }

        var app: AppModel { current!.app }
        var controller: ServerAccountController { current!.controller }
        var host: CompanionHostModel { current!.host }
        var serverID: String? {
            if case .ready(let id, _) = controller.enrollment { id } else { nil }
        }

        var serverRequest: AccountApprovalRequest? {
            if case .awaitingApproval(let request) = controller.enrollment { request } else { nil }
        }

        func open() {
            do {
                let app = try AppModel(channel: .development,
                    applicationSupportDirectory: folder.appending(path: "app"), terminalEngine: nil,
                    startsTerminalProcesses: false, browserLauncherURL: nil)
                let account = folder.appending(path: "srv/server-account")
                let program = program
                let controller = ServerAccountController(
                    commands: ServerAccountProcess(accountDirectory: account, executable: { program }),
                    accountDirectory: account)
                app.serverAccount = controller
                let host = CompanionHostModel(appModel: app, channel: .development, storageNamespace: "two-mac",
                    secrets: secrets, defaults: UserDefaults(suiteName: suite)!,
                    authorityExecutable: { program })
                current = (app, controller, host)
            } catch {
                XCTFail("The app did not open: \(error)")
            }
        }

        /// What quitting does: the commands under way die with the app and nothing is tidied up.
        func quit() {
            guard let current else { return }
            current.controller.cancel()
            current.app.stopAccountWorkspaces()
        }

        func forget() { UserDefaults.standard.removePersistentDomain(forName: suite) }
    }

    /// A machine's folder and its running server.
    private func machine(_ name: String, _ run: Run) throws -> Machine {
        let folder = run.root.appending(path: name)
        let files = FileManager.default
        for part in ["", "home", "work", "app", "srv", "srv/restore"] {
            try files.createDirectory(at: folder.appending(path: part), withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
        }
        var environment = run.relayEnvironment
        environment["HOME"] = folder.appending(path: "home").path
        environment["TMPDIR"] = folder.appending(path: "work").path
        environment["SHELL"] = "/bin/sh"
        environment["MYTERM_RESTORE_DIRECTORY"] = folder.appending(path: "srv/restore").path
        // Every command and the server itself run with this machine's own home.
        let program = folder.appending(path: "myterm-server")
        let exports = environment.map { "export \($0.key)='\($0.value)'" }.sorted().joined(separator: "\n")
        try Data("#!/bin/sh\n\(exports)\nexec '\(run.server.path)' \"$@\"\n".utf8).write(to: program)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)

        let server = Process()
        server.executableURL = program
        server.arguments = [folder.appending(path: "terminal.sock").path]
        let log = folder.appending(path: "server.log")
        _ = files.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        server.standardOutput = output
        server.standardError = output
        try server.run()
        processes.append(server)

        let machine = Machine(folder: folder, program: program)
        machines.append(machine)
        addTeardownBlock { @MainActor in machine.forget() }
        return machine
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        let states = machines.map { machine in
            "\(machine.folder.lastPathComponent): \(machine.host.status), \(machine.controller.enrollment), "
                + "\(machine.host.signInNotice ?? "")"
        }
        throw Failure(description: "Not within a minute: \(what). \(states.joined(separator: "; "))")
    }

    private struct Failure: Error, CustomStringConvertible { let description: String }
}
#endif
