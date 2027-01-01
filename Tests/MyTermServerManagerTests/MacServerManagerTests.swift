import Darwin
import Foundation
import MyTermContinuity
import SQLite3
import XCTest
@testable import MyTermUpdating

final class MacServerManagerTests: XCTestCase {
    func testBundledStartupPreparesPermissionIdentityWithoutARecoveryJournal() throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let server = BundledMacServer(namespace: namespace)
        var preparations = 0

        XCTAssertNil(try server.recover(preparingPermissionIdentity: { preparations += 1 }))

        XCTAssertEqual(preparations, 1)
    }

    func testSignedServerPermissionBundleIsTrustedForInstallation() throws {
        guard let path = ProcessInfo.processInfo.environment["MYTERM_SIGNED_PERMISSION_BUNDLE_TEST_PATH"] else {
            throw XCTSkip("Set MYTERM_SIGNED_PERMISSION_BUNDLE_TEST_PATH to a Developer ID-signed MyTerm permission bundle.")
        }
        let bundle = URL(fileURLWithPath: path, isDirectory: true)
        XCTAssertTrue(MacServerPermissionIdentity.isTrustedBundle(bundle))
        XCTAssertFalse(MacServerPermissionIdentity.isTrustedBundle(bundle.deletingLastPathComponent()))
    }

    func testActivationSocketNamesMatchTheRustSessionOwner() {
        let frontend = URL(fileURLWithPath: "/tmp/profile/terminal.sock")
        XCTAssertEqual(LocalRustWorkspaceServerLocation.ownerSocket(for: frontend).path, "/tmp/profile/.o.01f06b8e9a7ba6b1")
        XCTAssertEqual(LocalRustWorkspaceServerLocation.preflightSocket(for: frontend).path, "/tmp/profile/.p.01f06b8e9a7ba6b1")
    }

    func testGenerationAcceptsOnlyLocalFileURLsAndExactSystemAliases() throws {
        let generation = MacServerActivation.Generation(executable: URL(fileURLWithPath: "/private/var/tmp/myterm/tool"), manifest: nil)
        XCTAssertTrue(generation.matches(URL(fileURLWithPath: "/var/tmp/myterm/tool")))
        XCTAssertFalse(generation.matches(try XCTUnwrap(URL(string: "https://example.com/var/tmp/myterm/tool"))))
        XCTAssertFalse(generation.matches(try XCTUnwrap(URL(string: "file://example.com/var/tmp/myterm/tool"))))
        let nearAlias = MacServerActivation.Generation(executable: URL(fileURLWithPath: "/private/tmpx/myterm/tool"), manifest: nil)
        XCTAssertFalse(nearAlias.matches(URL(fileURLWithPath: "/tmpx/myterm/tool")))
    }

    func testBundledSupervisorAcceptsTheKernelTemporaryPathAliasForTheExactWorkspaceProfile() throws {
        let owner = try MacServerManager.Owner(name: nil)
        let namespace = URL(fileURLWithPath: "/tmp/myterm-alias-fixture/workspaces")
        let paths = MacServerManager.Paths(instance: "Local", owner: owner, managed: false,
            root: namespace.appendingPathComponent("server-activation"),
            runtime: URL(fileURLWithPath: "/private/tmp/myterm-alias-runtime"),
            label: "com.gordonbeeming.myterm.local-terminal.fixture", bundledNamespace: namespace)
        let supervisor = MacServerSupervisor(paths, launchctl: { _ in throw MacServerError("Could not find service") })
        let localPath = "/private/tmp/myterm-alias-fixture/workspaces/rust-terminal-servers/"
            + String(repeating: "a", count: 40) + "/MyTerm Terminal Server"
        XCTAssertTrue(supervisor.isLegacyBundledTool(URL(fileURLWithPath: localPath)))
        XCTAssertFalse(supervisor.isLegacyBundledTool(URL(fileURLWithPath: localPath.replacingOccurrences(
            of: "/workspaces/", with: "/other-workspaces/"))))
        XCTAssertFalse(supervisor.isLegacyBundledTool(URL(fileURLWithPath: localPath.replacingOccurrences(
            of: "MyTerm Terminal Server", with: "Another Executable"))))
    }

    private final class Commands {
        var ran: [(server: URL, arguments: [String])] = []
        var told: [String] = []
        var prints: [String] = []
        var status: Int32 = 0
    }

    func testAccountCommandsRunTheInstalledServerOnTheFolderTheServerReads() throws {
        let commands = Commands()
        let fixture = try Fixture(commands: commands)
        let installed = try fixture.run("install", "--instance", "personal")

        commands.prints = [#"{"state":"ready"}"#]
        XCTAssertNil(try fixture.cli.execute(["account", "create", "--instance", "personal", "--name", "Study Mac"]))

        // The server reads the folder beside MYTERM_RESTORE_DIRECTORY, which is `restore` in this state folder.
        let account = installed.stateDirectory.appendingPathComponent("server-account").path
        XCTAssertEqual(commands.ran.last?.server.path, installed.executable.path)
        XCTAssertEqual(commands.ran.last?.arguments, ["enrollment", "create-account", account,
                                                      "--relay", "https://myterm-relay.gordonbeeming.dev",
                                                      "--name", "Study Mac"])
        let next = try XCTUnwrap(commands.told.last)
        XCTAssertTrue(next.contains("account approve REQUEST-ID --instance personal"), next)
        XCTAssertTrue(next.contains("run --instance personal"), "A stopped manual server must say how to start it: \(next)")

        commands.prints = []
        let request = String(repeating: "a", count: 43)
        for (typed, sent) in [(["approve", request], ["approve", account, request]),
                              (["status"], ["status", account]),
                              (["devices"], ["devices", account]),
                              (["remove", "abc123"], ["remove-device", account, "abc123"]),
                              (["conversations", "off"], ["conversations", account, "off"])] {
            XCTAssertNil(try fixture.cli.execute(["account"] + typed + ["--instance", "personal"]))
            XCTAssertEqual(commands.ran.last?.arguments, ["enrollment"] + sent)
        }
        XCTAssertNil(try fixture.cli.execute(["agent-hooks", "install", "all", "--instance", "personal"]))
        XCTAssertEqual(commands.ran.last?.arguments, ["agent-hooks", "install", "all"])
    }

    func testAccountCommandsRefuseWhatTheyCannotDoCorrectly() throws {
        let commands = Commands()
        let fixture = try Fixture(commands: commands)
        XCTAssertThrowsError(try fixture.cli.execute(["account", "status", "--instance", "missing"]))
        _ = try fixture.run("install", "--instance", "personal")
        for arguments in [["account", "status"], ["account", "approve", "short", "--instance", "personal"],
                          ["account", "status", "--relay", "https://example.com", "--instance", "personal"],
                          ["account", "create", "--relay", "http://example.com", "--instance", "personal"],
                          ["account", "conversations", "maybe", "--instance", "personal"],
                          ["agent-hooks", "install", "vim", "--instance", "personal"]] {
            XCTAssertThrowsError(try fixture.cli.execute(arguments), arguments.joined(separator: " "))
        }
        XCTAssertThrowsError(try fixture.cli.execute(["account", "create", "--instance", "personal", "--owner", "someone"])) {
            XCTAssertTrue($0.localizedDescription.contains("managed unattended"), $0.localizedDescription)
        }
        XCTAssertTrue(commands.ran.isEmpty)

        commands.status = 1
        XCTAssertThrowsError(try fixture.cli.execute(["account", "create", "--instance", "personal"]))
        XCTAssertTrue(commands.told.isEmpty, "A failed sign-in must not say what to do next.")

        _ = try fixture.run("uninstall", "--instance", "personal")
        commands.status = 0
        XCTAssertThrowsError(try fixture.cli.execute(["account", "status", "--instance", "personal"]))
    }

    private func temporaryProfile() throws -> (home: URL, server: BundledMacServer, job: LocalRustServerJob) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("myterm-adopt-\(UUID().uuidString)")
        let namespace = home.appendingPathComponent("Library/Application Support/myterm/workspaces")
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: true)
        let server = BundledMacServer(namespace: namespace)
        let job = LocalRustServerJob(location: server.location, home: home)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: server.location.runtime)
        }
        return (home, server, job)
    }

    private func printed(file: URL, program: String) -> Data {
        Data("service = {\n\tpath = \(file.path)\n\tprogram = \(program)\n}\n".utf8)
    }

    /// The updater and the app write one definition, so neither reloads what the other wrote.
    func testTheUpdaterWritesTheSameBundledDefinitionAsTheApp() throws {
        let (_, server, _) = try temporaryProfile()
        let paths = MacServerManager.Paths(instance: "Local", owner: try MacServerManager.Owner(name: nil),
            managed: false, root: server.location.activationDirectory, runtime: server.location.runtime,
            label: server.location.label, bundledNamespace: server.location.namespace)
        try FileManager.default.createDirectory(at: paths.runtime, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let plist = paths.plist(.manual, label: paths.label)
        let executable = URL(fileURLWithPath: "/Applications/MyTerm.app/Contents/MacOS/myterm-server")

        try MacServerSupervisor(paths, launchctl: { _ in Data() }).applyRegistration(
            plist, arguments: [executable.path, paths.publicSocket.path], role: .foreground, persist: false,
            isRegistered: true, isRunning: true)

        let job = try XCTUnwrap(paths.bundledJob)
        XCTAssertEqual(try Data(contentsOf: plist), try job.definition(
            executable: executable, socketPath: paths.publicSocket.path,
            association: MacServerPermissionIdentity.launchdAssociation(managed: false)))
    }

    func testAnOlderLoadedJobIsReplacedAndACurrentOneIsLeftAlone() throws {
        let (_, server, job) = try temporaryProfile()
        let program = "/Applications/MyTerm.app/Contents/MacOS/myterm-server"
        try FileManager.default.createDirectory(at: job.location.runtime, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // What earlier releases wrote: no login start and no KeepAlive.
        let older = try PropertyListSerialization.data(fromPropertyList: [
            "Label": job.location.label, "ProgramArguments": [program, "/tmp/terminal.sock"], "RunAtLoad": true,
        ], format: .xml, options: 0)
        try older.write(to: job.runtimeFile)
        var replaced = 0
        let loaded = printed(file: job.runtimeFile, program: program)

        XCTAssertEqual(try server.adoptStartupDefinition(job: job, launchctl: { _ in loaded },
                                                         replace: { replaced += 1; return "" }, executable: { nil }), .replaced)
        XCTAssertEqual(replaced, 1)

        let wanted = try job.definition(executable: URL(fileURLWithPath: program), socketPath: "/tmp/terminal.sock",
            association: MacServerPermissionIdentity.launchdAssociation(managed: false))
        try job.write(wanted)
        let current = printed(file: job.loginFile, program: program)
        XCTAssertEqual(try server.adoptStartupDefinition(job: job, launchctl: { _ in current },
                                                         replace: { replaced += 1; return "" }, executable: { nil }), .current)
        XCTAssertEqual(replaced, 1)
    }

    func testAnOlderJobStaysRunningWhenItsSessionOwnerCannotBeVerified() throws {
        let (_, server, job) = try temporaryProfile()
        let loaded = printed(file: job.runtimeFile, program: "/x/myterm-server")

        let result = try server.adoptStartupDefinition(job: job, launchctl: { _ in loaded },
            replace: { throw MacServerError("The session owner could not be verified.") }, executable: { nil })

        guard case .deferred(let reason) = result else { return XCTFail("expected a deferral, got \(result)") }
        XCTAssertTrue(reason.contains("The session owner could not be verified."))
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.loginFile.path))
    }

    func testADefinitionNamingARemovedReleaseIsPointedAtTheSelectedOne() throws {
        let (home, server, job) = try temporaryProfile()
        let selected = home.appendingPathComponent("selected/myterm-server")
        try FileManager.default.createDirectory(at: selected.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("server".utf8).write(to: selected)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: selected.path)
        try job.write(job.definition(executable: home.appendingPathComponent("pruned/myterm-server"),
                                     socketPath: "/tmp/terminal.sock", association: nil))

        try server.keepStartupDefinitionRunnable(job: job, selected: selected, socketPath: "/tmp/terminal.sock",
                                                 isLoaded: true)

        let program = try XCTUnwrap(job.program(of: job.file))
        XCTAssertEqual(program.path, selected.path)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: program.path))
        // A program that still runs is left as it is.
        let saved = try Data(contentsOf: job.file)
        try server.keepStartupDefinitionRunnable(job: job, selected: home.appendingPathComponent("other"),
                                                 socketPath: "/tmp/terminal.sock", isLoaded: true)
        XCTAssertEqual(try Data(contentsOf: job.file), saved)
    }

    /// Cleanup after an update keeps the release the startup definition still names.
    func testPruningKeepsTheReleaseTheStartupDefinitionNames() throws {
        let (_, server, _) = try temporaryProfile()
        let paths = MacServerManager.Paths(instance: "Local", owner: try MacServerManager.Owner(name: nil),
            managed: false, root: server.location.activationDirectory, runtime: server.location.runtime,
            label: server.location.label, bundledNamespace: server.location.namespace)
        let files = FileManager.default
        try files.createDirectory(at: paths.runtime, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        try files.createDirectory(at: paths.payloads, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        let named = paths.payloads.appendingPathComponent(String(repeating: "a", count: 64))
        let unused = paths.payloads.appendingPathComponent(String(repeating: "b", count: 64))
        for folder in [named, unused] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
        }
        let program = named.appendingPathComponent("myterm-server")
        try MacServerSupervisor(paths, launchctl: { _ in Data() }).applyRegistration(
            paths.plist(.manual, label: paths.label),
            arguments: [program.path, paths.publicSocket.path], role: .foreground, persist: false,
            isRegistered: true, isRunning: true)

        let supervisor = MacServerSupervisor(paths, launchctl: { _ in throw MacServerError("Could not find service") })
        try supervisor.prunePayloads(retaining: [], startup: .manual)

        XCTAssertTrue(files.fileExists(atPath: named.path))
        XCTAssertFalse(files.fileExists(atPath: unused.path))
    }

    private func release(_ name: String, in home: URL) throws -> URL {
        let server = home.appendingPathComponent(name + "/myterm-server")
        try FileManager.default.createDirectory(at: server.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("server".utf8).write(to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: server.path)
        return server
    }

    private let notLoaded: ([String]) throws -> Data = { _ in throw MacServerError("Could not find service") }

    /// Nothing else may start the server before the next login, and the phone needs it then.
    func testAProfileWithNoLoadedJobGetsALoginDefinition() throws {
        let (home, server, job) = try temporaryProfile()
        let selected = try release("selected", in: home)

        XCTAssertEqual(try server.adoptStartupDefinition(job: job, launchctl: notLoaded,
            replace: { XCTFail("nothing to replace"); return "" }, executable: { selected }), .current)

        XCTAssertEqual(try job.program(of: job.loginFile)?.path, selected.path)
    }

    func testAnUpdateThatSaysItIsReadyHasWrittenTheLoginDefinition() throws {
        let (home, server, job) = try temporaryProfile()
        let selected = try release("selected", in: home)
        let update = { try server.keepingLoginStart(job: job, socketPath: "/tmp/terminal.sock",
            launchctl: self.notLoaded, selected: { selected }) { "Local server 2.0 is ready." } }

        XCTAssertEqual(try update(), "Local server 2.0 is ready.")
        XCTAssertEqual(try job.program(of: job.loginFile)?.path, selected.path)

        // With nothing loaded, a definition of an older release moves to the selected one.
        try job.write(job.definition(executable: release("older", in: home), socketPath: "/tmp/terminal.sock",
                                     association: nil))
        _ = try update()
        XCTAssertEqual(try job.program(of: job.loginFile)?.path, selected.path)
    }

    /// A workspaces folder and an older app to switch its server to.
    private func switchBackProfile() throws -> (profile: URL, restore: URL, older: URL) {
        let (home, server, _) = try temporaryProfile()
        let profile = server.location.namespace
        let restore = profile.appendingPathComponent("restore-state", isDirectory: true)
        try FileManager.default.createDirectory(at: restore, withIntermediateDirectories: true)
        let older = home.appendingPathComponent("older/myterm.app", isDirectory: true)
        let resources = older.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleShortVersionString": "1.9.0", "CFBundleVersion": "1", "MyTermReleaseChannel": "stable",
        ], format: .xml, options: 0).write(to: older.appendingPathComponent("Contents/Info.plist"))
        let digest = String(repeating: "a", count: 64)
        try Data(#"{"schema":1,"version":"1.9.0","build":"1","channel":"stable","serverSHA256":"\#(digest)","managerSHA256":"\#(digest)"}"#.utf8)
            .write(to: resources.appendingPathComponent("MyTermServerManifest.json"))
        return (profile, restore, older)
    }

    private func bundledSwitch(_ command: String, _ setup: (profile: URL, restore: URL, older: URL),
                               _ extra: [String] = []) -> String {
        let manager = MacServerManager(context: .init(), verifySource: MacServerProvenance.readManifest,
                                       verifyInstalled: { _, _ in })
        var arguments = [command, "--namespace", setup.profile.path, "--source-app", setup.older.path]
        if command == "update-bundled" { arguments += ["--current-app", setup.older.path] }
        do {
            _ = try manager.execute(arguments + extra)
            return ""
        } catch {
            return error.localizedDescription
        }
    }

    func testTheAppsServerIsNotSwitchedBackOverTerminalsAnOlderReleaseCannotSee() throws {
        let setup = try switchBackProfile()
        for place in [0, 1] {
            try Data(#"{"version":1,"sessions":[{}]}"#.utf8)
                .write(to: ServerSwitchBack.savedSessions(in: setup.restore, place: place))
        }

        for (command, extra) in [("update-bundled", []), ("update-bundled", ["--confirm-switch-back"]),
                                 ("sync-bundled", [])] {
            let refusal = bundledSwitch(command, setup, extra)
            XCTAssertTrue(refusal.contains("still on the previous server"), "\(command) \(extra): \(refusal)")
        }
    }

    func testHiddenConversationsAreAcceptedByAPersonAndNeverByAPackageManager() throws {
        let setup = try switchBackProfile()
        let folder = setup.restore.appendingPathComponent("conversations", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appendingPathComponent("conversations-2.sqlite").path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, """
            CREATE TABLE moves(id TEXT);
            CREATE TABLE conversations(id TEXT, summary TEXT);
            CREATE TABLE messages(conversation TEXT, delivery TEXT);
            INSERT INTO conversations VALUES ('one', '{"state":{"kind":"idle"}}');
            """, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(database), SQLITE_OK)

        let asked = bundledSwitch("update-bundled", setup)
        XCTAssertTrue(asked.contains("Repeat with --confirm-switch-back"), asked)
        let unattended = bundledSwitch("sync-bundled", setup)
        XCTAssertTrue(unattended.contains("can’t be used in 1.9.0. It stays"), unattended)
        XCTAssertFalse(unattended.contains("--confirm-switch-back"), unattended)
        XCTAssertFalse(bundledSwitch("sync-bundled", setup, ["--confirm-switch-back"]).contains("can’t be used"))
        // Past the question, this unsigned stand-in is refused for what it is.
        let confirmed = bundledSwitch("update-bundled", setup, ["--confirm-switch-back"])
        XCTAssertFalse(confirmed.contains("can’t be used"), confirmed)
        XCTAssertFalse(confirmed.isEmpty)
    }

    func testStatusSaysWhatEachOwnerRunsAndHowManyTerminalsAreStillEarlier() throws {
        let (home, _, _) = try temporaryProfile()
        let restore = home.appendingPathComponent("restore", isDirectory: true)
        try FileManager.default.createDirectory(at: restore, withIntermediateDirectories: true)
        func server(_ version: String) throws -> URL {
            let contents = home.appendingPathComponent("\(version)/MyTerm Server.app/Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"),
                                                    withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleShortVersionString": version],
                format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
            return contents.appendingPathComponent("MacOS/myterm-server")
        }
        let older = try server("1.9.0"), newer = try server("2.0.0")
        // New terminals go to the first listed.
        try Data(#"{"version":1,"owners":[{"number":1,"process":{"pid":22}},{"number":0,"process":{"pid":11}}],"moves":[]}"#.utf8)
            .write(to: restore.appendingPathComponent("owners.json"))
        try Data(#"{"version":1,"sessions":[{},{}]}"#.utf8)
            .write(to: ServerSwitchBack.savedSessions(in: restore, place: 0))
        try Data(#"{"version":1,"sessions":[{}]}"#.utf8)
            .write(to: ServerSwitchBack.savedSessions(in: restore, place: 1))
        func report() -> MacServerOwnerReport {
            MacServerOwnerReport(restoreDirectory: restore, running: [11, 22], selectedVersion: "2.0.0",
                                 executable: { $0 == 11 ? older : newer })
        }

        XCTAssertEqual(report().owners, [.init(pid: 11, version: "1.9.0", sessions: 2),
                                         .init(pid: 22, version: "2.0.0", sessions: 1)])
        XCTAssertEqual(report().sessionsOnEarlierVersions, 2)

        try Data("torn".utf8).write(to: ServerSwitchBack.savedSessions(in: restore, place: 0))
        XCTAssertNil(report().owners[0].sessions)
        XCTAssertNil(report().sessionsOnEarlierVersions, "An unreadable list is not an empty one")
    }

    func testManualInstallSurvivesSourceRemovalAndRetainsOnlySelectedInstancesState() throws {
        let fixture = try Fixture()
        let alpha = try fixture.run("install", "--instance", "alpha", "--startup", "manual")
        let beta = try fixture.run("install", "--instance", "beta", "--startup", "manual",
                           "--pin", "1.2.3")
        let key = alpha.stateDirectory.appendingPathComponent("server-signing.key")
        try Data("retained fixture enrollment key".utf8).write(to: key)
        XCTAssertNotEqual(alpha.socketPath, beta.socketPath)
        XCTAssertNotEqual(alpha.stateDirectory, beta.stateDirectory)
        XCTAssertEqual(beta.pinnedVersion, "1.2.3")
        XCTAssertFalse(beta.automaticActivation)

        try FileManager.default.removeItem(at: fixture.app)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: alpha.executable.path))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: alpha.manager.path))
        XCTAssertEqual(try fixture.run("status", "--instance", "alpha").version, "1.2.3")
        _ = try fixture.run("uninstall", "--instance", "alpha")
        XCTAssertFalse(FileManager.default.fileExists(atPath: alpha.executable.path))
        XCTAssertEqual(try Data(contentsOf: key), Data("retained fixture enrollment key".utf8))
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: beta.executable.path))
    }

    func testLiveUpdateFromPreviousServerNameKeepsTheOldGenerationForRollback() throws {
        let live = LiveInstance()
        let fixture = try Fixture(activationRuntime: live.runtime)
        let previousName = LocalRustWorkspaceServerLocation.previousExecutableName
        let previousSource = fixture.server.deletingLastPathComponent().appendingPathComponent(previousName)
        try FileManager.default.moveItem(at: fixture.server, to: previousSource)
        let initial = try fixture.run("install", "--instance", "rename")
        XCTAssertEqual(initial.executable.lastPathComponent, previousName)
        live.frontend = initial.executable

        try Data("new executable".utf8).write(to: fixture.server)
        fixture.release.serverHash = try ApplicationUpdate.digest(fixture.server)
        fixture.releaseVersion = "1.2.4"
        let updated = try fixture.run("update", "--instance", "rename")

        XCTAssertEqual(updated.executable.lastPathComponent, "myterm-server")
        XCTAssertEqual(updated.instanceID, initial.instanceID)
        XCTAssertEqual(updated.stateDirectory, initial.stateDirectory)
        XCTAssertEqual(live.frontendDuringPreflight, [initial.executable])
        XCTAssertEqual(live.selections, [updated.executable])
        XCTAssertTrue(FileManager.default.fileExists(atPath: initial.executable.path))
    }

    func testReinstallCanResetUpdatePolicyWithoutErasingState() throws {
        let fixture = try Fixture()
        let installed = try fixture.run("install", "--instance", "retained-policy", "--pin", "1.2.3")
        let key = installed.stateDirectory.appendingPathComponent("server-signing.key")
        try Data("retained key".utf8).write(to: key)
        _ = try fixture.run("uninstall", "--instance", "retained-policy")
        let unchanged = try fixture.run("install", "--instance", "retained-policy")
        XCTAssertEqual(unchanged.pinnedVersion, "1.2.3")
        XCTAssertFalse(unchanged.automaticActivation)
        XCTAssertThrowsError(try fixture.run("install", "--instance", "retained-policy", "--reset-update-policy"))

        _ = try fixture.run("uninstall", "--instance", "retained-policy")
        XCTAssertThrowsError(try fixture.run("install", "--instance", "retained-policy", "--reset-update-policy", "--no-auto-update"))
        let reset = try fixture.run("install", "--instance", "retained-policy", "--reset-update-policy")
        XCTAssertNil(reset.pinnedVersion)
        XCTAssertTrue(reset.automaticActivation)
        XCTAssertEqual(reset.instanceID, installed.instanceID)
        XCTAssertEqual(try Data(contentsOf: key), Data("retained key".utf8))
    }

    func testVerificationProtectsExistingInstanceAndRepairRestoresTheExactMissingPayload() throws {
        let fixture = try Fixture()
        let initial = try fixture.run("install", "--instance", "build")
        try FileManager.default.removeItem(at: initial.executable)
        try Data("changed source after signing".utf8).write(to: fixture.server)
        XCTAssertThrowsError(try fixture.run("repair", "--instance", "build", "--action", "payload")) {
            XCTAssertTrue($0.localizedDescription.contains("SHA-256"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: initial.executable.path))

        try Fixture.serverBytes.write(to: fixture.server)
        let repaired = try fixture.run("repair", "--instance", "build", "--action", "payload")
        XCTAssertEqual(repaired.instanceID, initial.instanceID)
        XCTAssertEqual(repaired.executable, initial.executable)
        XCTAssertEqual(try Data(contentsOf: repaired.executable), Fixture.serverBytes)
        XCTAssertEqual(chmod(repaired.stateDirectory.path, 0o755), 0)
        _ = try fixture.run("repair", "--instance", "build", "--action", "permissions")
        var info = stat()
        XCTAssertEqual(stat(repaired.stateDirectory.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    func testUninstallRequiresConfirmationForASupervisedServiceAndEraseIsExplicit() throws {
        var managedProgram: URL?
        let fixture = try Fixture { args in
            if let manager = managedProgram {
                if args.first == "print" { return Data("program = \(manager.path)\n".utf8) }
                if args.first == "bootout" {
                    managedProgram = nil
                    return Data()
                }
            }
            throw MacServerError("Could not find service")
        }
        let initial = try fixture.run("install", "--instance", "active")
        managedProgram = initial.manager
        let key = initial.stateDirectory.appendingPathComponent("server-signing.key")
        try Data("keep the saved identity".utf8).write(to: key)
        XCTAssertThrowsError(try fixture.run("uninstall", "--instance", "active", "--erase")) {
            XCTAssertTrue($0.localizedDescription.contains("--confirm-stop"))
        }
        XCTAssertNotNil(managedProgram)
        XCTAssertTrue(FileManager.default.fileExists(atPath: key.path))
        let removed = try fixture.run("uninstall", "--instance", "active", "--erase", "--confirm-stop")
        XCTAssertFalse(removed.installed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: key.path))
        let replacement = try fixture.run("install", "--instance", "active")
        XCTAssertNotEqual(replacement.instanceID, initial.instanceID)
    }

    func testManagedAndWrongPinAreRejectedBeforeChangingAnInstance() throws {
        let fixture = try Fixture()
        XCTAssertThrowsError(try fixture.run("install", "--instance", "build", "--owner", "root")) {
            XCTAssertTrue($0.localizedDescription.contains("Administrator approval"))
        }
        XCTAssertThrowsError(try fixture.run("install", "--instance", "build", "--pin", "9.0.0")) {
            XCTAssertTrue($0.localizedDescription.contains("pinned version"))
        }
        let installed = try fixture.run("install", "--instance", "build", "--pin", "1.2.3")
        XCTAssertEqual(installed.pinnedVersion, "1.2.3")
    }

    func testRetainedIdentityRejectsOlderReleaseAndInterruptedEraseBlocksReinstall() throws {
        let fixture = try Fixture()
        let initial = try fixture.run("install", "--instance", "retained")
        let key = initial.stateDirectory.appendingPathComponent("server-signing.key")
        try Data("saved identity".utf8).write(to: key)
        _ = try fixture.run("uninstall", "--instance", "retained")
        fixture.releaseVersion = "1.2.2"
        XCTAssertThrowsError(try fixture.run("install", "--instance", "retained")) {
            XCTAssertTrue($0.localizedDescription.contains("older"))
        }
        XCTAssertEqual(try fixture.run("status", "--instance", "retained").instanceID, initial.instanceID)
        XCTAssertEqual(chmod(initial.stateDirectory.path, 0o755), 0)
        XCTAssertThrowsError(try fixture.run("uninstall", "--instance", "retained", "--erase"))
        fixture.releaseVersion = "1.2.3"
        XCTAssertThrowsError(try fixture.run("install", "--instance", "retained")) {
            XCTAssertTrue($0.localizedDescription.contains("uninstall"))
        }
        XCTAssertEqual(chmod(initial.stateDirectory.path, 0o700), 0)
        _ = try fixture.run("uninstall", "--instance", "retained")
        let reinstalled = try fixture.run("install", "--instance", "retained")
        XCTAssertNotEqual(reinstalled.instanceID, initial.instanceID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: key.path))
    }

    func testRepairReplacesCorruptVerifiedCopiesOnlyWithTheMatchingRelease() throws {
        let fixture = try Fixture()
        let installed = try fixture.run("install", "--instance", "repair")
        try Data("invalid server".utf8).write(to: installed.executable)
        try Data("invalid manager".utf8).write(to: installed.manager)
        _ = try fixture.run("repair", "--instance", "repair", "--action", "payload")
        XCTAssertEqual(try Data(contentsOf: installed.executable), Fixture.serverBytes)
        XCTAssertEqual(try Data(contentsOf: installed.manager), Fixture.managerBytes)
    }

    func testFailedSupervisedStartupRemainsRetryable() throws {
        var launchAttempts = 0
        let fixture = try Fixture { _ in
            launchAttempts += 1
            throw MacServerError("Could not bootstrap fixture")
        }
        for _ in 0..<2 {
            XCTAssertThrowsError(try fixture.run("install", "--instance", "login", "--startup", "login")) {
                XCTAssertTrue($0.localizedDescription.contains("session owner"), $0.localizedDescription)
            }
        }
        XCTAssertEqual(launchAttempts, 0)
    }

    func testLaunchdFailureAfterCapabilityCheckIsRetried() throws {
        var launchAttempts = 0
        let capableServer = Data("#!/bin/sh\nprintf 'session-owner-v1\\n'\n".utf8)
        let fixture = try Fixture(serverBytes: capableServer) { _ in
            launchAttempts += 1
            throw MacServerError("launchd fixture unavailable")
        }
        for _ in 0..<2 {
            XCTAssertThrowsError(try fixture.run("install", "--instance", "login", "--startup", "login")) {
                XCTAssertTrue($0.localizedDescription.contains("launchd fixture unavailable"))
            }
        }
        XCTAssertEqual(launchAttempts, 2)
    }

    func testVerifiedUpdateSelectsOneGenerationAndRetainsTheInstanceAndKeys() throws {
        let capableServer = Data("#!/bin/sh\nprintf 'session-owner-v1\\n'\n".utf8)
        let fixture = try Fixture(serverBytes: capableServer)
        let before = try fixture.run("install", "--instance", "update")
        let key = before.stateDirectory.appendingPathComponent("server-signing.key")
        let identity = Data("saved identity".utf8)
        try identity.write(to: key)
        fixture.releaseVersion = "1.2.4"

        let after = try fixture.run("update", "--instance", "update", "--automatic")
        XCTAssertEqual(after.version, "1.2.4")
        XCTAssertEqual(after.instanceID, before.instanceID)
        XCTAssertEqual(after.socketPath, before.socketPath)
        XCTAssertEqual(try Data(contentsOf: key), identity)
        XCTAssertEqual(try fixture.run("update", "--instance", "update", "--automatic").version, after.version)
    }

    func testLiveUpdatePreflightsWhileThePreviousGenerationServesAndKeepsItsOwner() throws {
        let live = LiveInstance()
        let fixture = try Fixture(activationRuntime: live.runtime)
        let installed = try fixture.run("install", "--instance", "active")
        live.frontend = installed.executable
        fixture.releaseVersion = "1.2.4"

        let activated = try fixture.run("update", "--instance", "active", "--automatic")
        XCTAssertEqual(live.frontendDuringPreflight, [installed.executable])
        XCTAssertEqual(live.frontend, activated.executable)
        XCTAssertEqual(live.selections, [activated.executable])
        XCTAssertEqual(activated.instanceID, installed.instanceID)
        XCTAssertTrue(activated.activationStatus?.contains("activated") == true)
        XCTAssertEqual(try fixture.run("update", "--instance", "active", "--automatic").executable, activated.executable)
        XCTAssertEqual(live.selections, [activated.executable])
    }

    func testRestartPreflightsTheRunningGenerationAndRetainsTheSameOwner() throws {
        let live = LiveInstance()
        let fixture = try Fixture(activationRuntime: live.runtime)
        let installed = try fixture.run("install", "--instance", "restart")
        live.frontend = installed.executable
        let generation = MacServerActivation.Generation(executable: installed.executable, manifest: nil)
        let transaction = MacServerActivation(file: fixture.root.appendingPathComponent("restart.json"),
            uid: getuid(), runtime: live.runtime,
            verify: { XCTAssertEqual($0, generation) },
            commit: { XCTAssertEqual($0, generation) })

        try transaction.restartFrontend(generation, owner: live.owner)

        XCTAssertEqual(live.frontendDuringPreflight, [installed.executable])
        XCTAssertEqual(live.selections, [installed.executable])
        XCTAssertEqual(try transaction.read()?.phase, .activated)
    }

    func testFailedRestartCanRecoverThePreviouslyUnselectedFrontend() throws {
        let live = LiveInstance()
        let fixture = try Fixture(activationRuntime: live.runtime)
        let installed = try fixture.run("install", "--instance", "restart")
        live.frontend = installed.executable
        live.unavailable = true
        let generation = MacServerActivation.Generation(executable: installed.executable, manifest: nil)
        let transaction = MacServerActivation(file: fixture.root.appendingPathComponent("restart.json"),
            uid: getuid(), runtime: live.runtime, verify: { XCTAssertEqual($0, generation) },
            commit: { XCTAssertEqual($0, generation) })

        XCTAssertThrowsError(try transaction.restartFrontend(generation, owner: live.owner))
        XCTAssertNil(live.frontend)
        XCTAssertEqual(try transaction.read()?.phase, .repair)
        XCTAssertEqual(try transaction.read()?.owner, live.owner)
        XCTAssertEqual(try transaction.read()?.previous, generation)

        live.unavailable = false
        XCTAssertEqual(try transaction.recover()?.phase, .restored)
        XCTAssertEqual(live.frontend, installed.executable)
    }

    func testVerifiedUpdateCanTakeOverRecoveryFromAFailedRestart() throws {
        let live = LiveInstance()
        let fixture = try Fixture(activationRuntime: live.runtime)
        let installed = try fixture.run("install", "--instance", "restart")
        let replacement = try fixture.run("install", "--instance", "replacement")
        let previous = MacServerActivation.Generation(executable: installed.executable, manifest: nil)
        let next = MacServerActivation.Generation(executable: replacement.executable, manifest: nil)
        live.frontend = previous.executable
        live.unavailable = true
        let restart = MacServerActivation(file: fixture.root.appendingPathComponent("restart.json"),
            uid: getuid(), runtime: live.runtime, verify: { _ in }, commit: { _ in })
        XCTAssertThrowsError(try restart.restartFrontend(previous, owner: live.owner))
        let failedRestart = try XCTUnwrap(restart.read())
        XCTAssertEqual(failedRestart.phase, .repair)

        live.unavailable = false
        let update = MacServerActivation(file: fixture.root.appendingPathComponent("activation.json"),
            uid: getuid(), runtime: live.runtime, verify: { XCTAssertEqual($0, next) },
            commit: { XCTAssertEqual($0, next) })
        XCTAssertEqual(try update.repair(next, using: failedRestart, adoptingJournal: restart.file).phase, .activated)
        XCTAssertNil(try restart.read())
        XCTAssertEqual(live.frontend, next.executable)
        XCTAssertEqual(try update.read()?.owner, live.owner)
    }

    func testReadinessFailureRetainsKeysAndRecoversPreviousFrontendWhenCompatible() throws {
        let live = LiveInstance()
        let fixture = try Fixture(activationRuntime: live.runtime)
        let installed = try fixture.run("install", "--instance", "active")
        let key = installed.stateDirectory.appendingPathComponent("server-signing.key")
        try Data("enrollment".utf8).write(to: key)
        live.frontend = installed.executable
        live.unavailable = true
        fixture.releaseVersion = "1.2.4"

        XCTAssertThrowsError(try fixture.run("update", "--instance", "active")) {
            XCTAssertTrue($0.localizedDescription.contains("needs repair"))
        }
        let repair = try fixture.run("status", "--instance", "active")
        XCTAssertTrue(repair.activationStatus?.contains("needs repair") == true)
        XCTAssertEqual(repair.instanceID, installed.instanceID)
        XCTAssertEqual(try Data(contentsOf: key), Data("enrollment".utf8))

        live.unavailable = false
        let restored = try fixture.run("status", "--instance", "active")
        XCTAssertEqual(live.frontend, installed.executable)
        XCTAssertEqual(restored.version, installed.version)
        XCTAssertTrue(restored.activationStatus?.contains("previous server is serving") == true)
    }

    func testEndedOwnerDoesNotBlockAColdUpdateAndFailedAutomaticCandidateRequiresExplicitRetry() throws {
        let live = LiveInstance()
        let fixture = try Fixture(serverBytes: Data("#!/bin/sh\nprintf 'session-owner-v1\\n'\n".utf8),
                                  activationRuntime: live.runtime)
        let installed = try fixture.run("install", "--instance", "interrupted")
        live.frontend = installed.executable
        live.unavailable = true
        fixture.releaseVersion = "1.2.4"
        XCTAssertThrowsError(try fixture.run("update", "--instance", "interrupted", "--automatic"))
        live.ownerExited = true

        let retired = try fixture.run("status", "--instance", "interrupted")
        XCTAssertTrue(retired.activationStatus?.contains("owner exited") == true)
        XCTAssertEqual(retired.failedAutomaticUpdateVersion, "1.2.4")
        XCTAssertThrowsError(try fixture.run("update", "--instance", "interrupted", "--automatic"))
        let repaired = try fixture.run("update", "--instance", "interrupted")
        XCTAssertEqual(repaired.version, "1.2.4")
        XCTAssertEqual(repaired.instanceID, installed.instanceID)
    }

    func testColdLoginUpdateRestoresThePreviousReleaseWhenStartupFails() throws {
        let live = LiveInstance()
        live.ownerExited = true
        var launches: [String] = []
        var runtime = live.runtime
        runtime.coldStart = { generation in
            let version = try XCTUnwrap(generation.manifest?.version)
            launches.append(version)
            if version == "1.2.4" { throw MacServerError("fixture startup timed out") }
            live.frontend = generation.executable
            live.ownerExited = false
        }
        let fixture = try Fixture(serverBytes: Data("#!/bin/sh\nprintf 'session-owner-v1\\n'\n".utf8),
                                  activationRuntime: runtime)
        let installed = try fixture.run("install", "--instance", "cold", "--startup", "login")
        live.frontend = nil
        live.ownerExited = true
        fixture.releaseVersion = "1.2.4"

        XCTAssertThrowsError(try fixture.run("update", "--instance", "cold"))
        let restored = try fixture.run("status", "--instance", "cold")
        XCTAssertEqual(launches, ["1.2.3", "1.2.4", "1.2.3"])
        XCTAssertEqual(restored.version, installed.version)
        XCTAssertEqual(restored.instanceID, installed.instanceID)
        XCTAssertEqual(live.frontend, installed.executable)
        XCTAssertEqual(restored.failedAutomaticUpdateVersion, "1.2.4")
    }

    func testColdRepairCanRetryAVerifiedReleaseAfterBothGenerationsExit() throws {
        let live = LiveInstance()
        live.ownerExited = true
        var canStart = true
        var runtime = live.runtime
        runtime.coldStart = { generation in
            guard canStart else { throw MacServerError("fixture startup timed out") }
            live.frontend = generation.executable
            live.ownerExited = false
        }
        let fixture = try Fixture(serverBytes: Data("#!/bin/sh\nprintf 'session-owner-v1\\n'\n".utf8),
                                  activationRuntime: runtime)
        let installed = try fixture.run("install", "--instance", "cold-repair", "--startup", "login")
        let key = installed.stateDirectory.appendingPathComponent("server-signing.key")
        try Data("unchanged enrollment".utf8).write(to: key)
        live.frontend = nil
        live.ownerExited = true
        canStart = false
        fixture.releaseVersion = "1.2.4"

        XCTAssertThrowsError(try fixture.run("update", "--instance", "cold-repair"))
        live.generationsExited = false
        let repairing = try fixture.run("status", "--instance", "cold-repair")
        XCTAssertTrue(repairing.activationStatus?.contains("needs repair") == true)
        XCTAssertThrowsError(try fixture.run("start", "--instance", "cold-repair"))
        live.generationsExited = true
        let retired = try fixture.run("status", "--instance", "cold-repair")
        XCTAssertEqual(retired.version, "1.2.3")
        XCTAssertTrue(retired.activationStatus?.contains("startup processes exited") == true)
        XCTAssertThrowsError(try fixture.run("update", "--instance", "cold-repair", "--automatic"))

        try FileManager.default.removeItem(at: installed.executable)
        canStart = true
        let repaired = try fixture.run("update", "--instance", "cold-repair")
        XCTAssertEqual(repaired.version, "1.2.4")
        XCTAssertEqual(repaired.instanceID, installed.instanceID)
        XCTAssertEqual(try Data(contentsOf: key), Data("unchanged enrollment".utf8))
    }

    func testColdRetirementValidatesAllJobsBeforeReplacingAHistoricalOwner() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = try MacServerManager.Owner(name: nil)
        let paths = MacServerManager.Paths(instance: "recover", owner: owner, managed: false,
            root: root, runtime: root.appendingPathComponent("runtime"), label: "com.gordonbeeming.myterm.fixture")
        let historical = paths.payloads.appendingPathComponent(String(repeating: "a", count: 64))
        let previous = paths.payloads.appendingPathComponent(String(repeating: "b", count: 64))
        let candidate = paths.payloads.appendingPathComponent(String(repeating: "c", count: 64))
        try FileManager.default.createDirectory(at: historical, withIntermediateDirectories: true)
        let manager = historical.appendingPathComponent(MacServerProvenance.managerName)
        try Data("verified manager".utf8).write(to: manager)
        XCTAssertEqual(chmod(manager.path, 0o700), 0)
        var jobs: [String: [String]] = [:]
        let frontendLabel = paths.domain + "/" + paths.label
        let ownerLabel = frontendLabel + ".session-owner"
        var removed: [String] = []
        var verified: [URL] = []
        let supervisor = MacServerSupervisor(paths, launchctl: { command in
            let label = command[1]
            if command[0] == "bootout" {
                removed.append(label)
                jobs[label] = nil
                return Data()
            }
            guard let job = jobs[label], let program = job.first else { throw MacServerError("Could not find service") }
            return Data((["program = \(program)", "arguments = {"] + job + ["}"]).joined(separator: "\n").utf8)
        }, verifyManager: { verified.append($0) })
        let manifest = MacServerProvenance.Manifest(schema: 1, version: "1.2.3", build: "1", channel: .stable,
            serverSHA256: String(repeating: "a", count: 64), managerSHA256: try ApplicationUpdate.digest(manager))
        let previousServer = previous.appendingPathComponent(MacServerProvenance.serverName)
        let candidateServer = candidate.appendingPathComponent(MacServerProvenance.serverName)
        jobs[frontendLabel] = [previous.appendingPathComponent(MacServerProvenance.managerName).path, "--service-entry"]
            + (try supervisor.entryArguments(executable: previousServer, manifest: manifest, role: .frontend))
        let ownerEntry = try [manager.path, "--service-entry"] + supervisor.entryArguments(
            executable: historical.appendingPathComponent(MacServerProvenance.serverName), manifest: manifest, role: .owner)
        var foreign = ownerEntry
        foreign[3] = root.appendingPathComponent("foreign.sock").path
        jobs[ownerLabel] = foreign
        let runtime = supervisor.activationRuntime(startup: .login, enabled: true)
        let before = MacServerActivation.Generation(executable: previousServer, manifest: manifest)
        let after = MacServerActivation.Generation(executable: candidateServer, manifest: manifest)

        XCTAssertThrowsError(try runtime.retireColdJobs(before, after))
        XCTAssertEqual(removed, [])
        jobs[ownerLabel] = ownerEntry
        try runtime.retireColdJobs(before, after)
        XCTAssertEqual(verified, [manager])
        XCTAssertEqual(removed, [frontendLabel, ownerLabel])
    }

    func testConfirmedStopRecoversAPartiallyStartedColdTrialWithoutStoppingAnUnrelatedJob() throws {
        let live = LiveInstance()
        live.ownerExited = true
        var runtime = live.runtime
        runtime.coldStart = { generation in
            live.ownerExited = false
            if generation.manifest?.version == "1.2.4" {
                throw MacServerError("fixture frontend did not start")
            }
            live.frontend = generation.executable
        }
        var arguments: [String]?
        var unrelated = true
        var bootouts = 0
        let fixture = try Fixture(serverBytes: Data("#!/bin/sh\nprintf 'session-owner-v1\\n'\n".utf8),
                                  activationRuntime: runtime) { command in
            guard command.last?.hasSuffix(".session-owner") == true, var job = arguments,
                  let program = job.first else { throw MacServerError("Could not find service") }
            if command.first == "bootout" {
                bootouts += 1
                arguments = nil
                live.ownerExited = true
                return Data()
            }
            if unrelated { job[3] = "/tmp/unrelated.sock" }
            let description = ["program = \(program)", "pid = \(live.owner.pid)", "arguments = {"] + job + ["}"]
            return Data(description.joined(separator: "\n").utf8)
        }
        let installed = try fixture.run("install", "--instance", "cold-partial", "--startup", "login", "--no-auto-update")
        live.frontend = nil
        live.ownerExited = true
        fixture.releaseVersion = "1.2.4"
        XCTAssertThrowsError(try fixture.run("update", "--instance", "cold-partial")) {
            XCTAssertTrue($0.localizedDescription.contains("stop --confirm-stop"))
        }
        let journal = installed.stateDirectory.deletingLastPathComponent().appendingPathComponent("activation.json")
        let record = try JSONDecoder().decode(MacServerActivation.Record.self, from: Data(contentsOf: journal))
        let manifest = try XCTUnwrap(record.candidate.manifest)
        let manager = record.candidate.executable.deletingLastPathComponent().appendingPathComponent(MacServerProvenance.managerName)
        arguments = [manager.path, "--service-entry", record.candidate.executable.path, installed.socketPath,
                     installed.stateDirectory.path, String(installed.ownerUID), manifest.serverSHA256, "owner", "file",
                     manifest.managerSHA256]

        XCTAssertThrowsError(try fixture.run("stop", "--instance", "cold-partial"))
        XCTAssertThrowsError(try fixture.run("stop", "--instance", "cold-partial", "--confirm-stop"))
        XCTAssertEqual(bootouts, 0)
        unrelated = false
        let stopped = try fixture.run("stop", "--instance", "cold-partial", "--confirm-stop")
        XCTAssertEqual(bootouts, 1)
        XCTAssertEqual(stopped.instanceID, installed.instanceID)
        XCTAssertEqual(stopped.version, installed.version)
        XCTAssertTrue(stopped.activationStatus?.contains("startup processes exited") == true)
    }

    func testOnlyConfirmedStopClearsRepairAfterADifferentOwnerStarts() throws {
        let live = LiveInstance()
        var registered: URL?
        var bootouts = 0
        let fixture = try Fixture(activationRuntime: live.runtime) { args in
            if args.first == "bootout" {
                bootouts += 1
                registered = nil
                live.ownerExited = true
                live.frontend = nil
                return Data()
            }
            if args.first == "print", let registered, args.last?.contains(".local-terminal.") == true,
               args.last?.hasSuffix(".updates") == false {
                return Data("program = \(registered.path)\n".utf8)
            }
            throw MacServerError("Could not find service")
        }
        let installed = try fixture.run("install", "--instance", "restarted-owner")
        let key = installed.stateDirectory.appendingPathComponent("server-signing.key")
        try Data("retained key".utf8).write(to: key)
        live.frontend = installed.executable
        live.unavailable = true
        fixture.releaseVersion = "1.2.4"
        XCTAssertThrowsError(try fixture.run("update", "--instance", "restarted-owner"))
        live.owner = .init(pid: 1702, startSeconds: 1237, startMicroseconds: 0)
        live.frontend = installed.executable
        registered = installed.manager

        let status = try fixture.run("status", "--instance", "restarted-owner")
        XCTAssertTrue(status.activationStatus?.contains("needs repair") == true)
        XCTAssertThrowsError(try fixture.run("stop", "--instance", "restarted-owner"))
        XCTAssertEqual(bootouts, 0)
        let stopped = try fixture.run("stop", "--instance", "restarted-owner", "--confirm-stop")
        XCTAssertEqual(bootouts, 1)
        XCTAssertTrue(stopped.activationStatus?.contains("owner exited") == true)
        XCTAssertEqual(stopped.instanceID, installed.instanceID)
        XCTAssertEqual(try Data(contentsOf: key), Data("retained key".utf8))
    }

    func testTamperedManagerCannotActivateAnOtherwiseCompatibleRelease() throws {
        let live = LiveInstance()
        let fixture = try Fixture(activationRuntime: live.runtime)
        let installed = try fixture.run("install", "--instance", "tampered")
        live.frontend = installed.executable
        fixture.releaseVersion = "1.2.4"
        let manager = fixture.app.appendingPathComponent("Contents/MacOS/MyTermServerManager")
        try Data("altered manager".utf8).write(to: manager)

        XCTAssertThrowsError(try fixture.run("update", "--instance", "tampered", "--automatic")) {
            XCTAssertTrue($0.localizedDescription.contains("SHA-256"))
        }
        XCTAssertEqual(live.frontend, installed.executable)
        XCTAssertTrue(live.selections.isEmpty)
        XCTAssertEqual(try fixture.run("status", "--instance", "tampered").version, installed.version)
    }

    func testStartingAPersonalInstanceSchedulesPollingOnlyWhenItsPolicyAllows() throws {
        let live = LiveInstance()
        var runtime = live.runtime
        runtime.coldStart = { generation in live.frontend = generation.executable }
        var jobs: [[String]] = []
        let fixture = try Fixture(activationRuntime: runtime) { arguments in
            guard arguments.first == "bootstrap" else { throw MacServerError("Could not find service") }
            let data = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
            let definition = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            XCTAssertEqual(definition["StartInterval"] as? Int, 3600)
            jobs.append(try XCTUnwrap(definition["ProgramArguments"] as? [String]))
            return Data()
        }
        let automatic = try fixture.run("install", "--instance", "personal")
        let pinned = try fixture.run("install", "--instance", "pinned", "--pin", "1.2.3")
        _ = try fixture.run("start", "--instance", automatic.instance)
        _ = try fixture.run("start", "--instance", pinned.instance)

        XCTAssertEqual(jobs, [[automatic.manager.path, "--poll-personal-updates", automatic.instance]])
    }

    func testUpdatePrunesOnlyPayloadsWithNoInstallationOrLaunchJobReference() throws {
        let live = LiveInstance()
        var referencedManager: URL?
        let fixture = try Fixture(activationRuntime: live.runtime) { command in
            if command.first == "print", command.last?.hasSuffix(".updates") == true,
               let referencedManager {
                return Data("program = \(referencedManager.path)\n".utf8)
            }
            throw MacServerError("Could not find service")
        }
        let installed = try fixture.run("install", "--instance", "prune")
        live.frontend = installed.executable
        let payloads = installed.executable.deletingLastPathComponent().deletingLastPathComponent()
        let orphan = payloads.appendingPathComponent(String(repeating: "a", count: 64))
        let registered = payloads.appendingPathComponent(String(repeating: "b", count: 64))
        for folder in [orphan, registered] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        referencedManager = registered.appendingPathComponent(MacServerProvenance.managerName)
        fixture.releaseVersion = "1.2.4"
        let updated = try fixture.run("update", "--instance", "prune")
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: registered.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.executable.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: updated.executable.path))
    }

    func testStartingRefreshesAnIdlePollerButKeepsTheRunningJob() throws {
        let live = LiveInstance()
        var runtime = live.runtime
        runtime.coldStart = { live.frontend = $0.executable }
        var old: URL?
        var running = true
        var mutations: [String] = []
        let fixture = try Fixture(activationRuntime: runtime) { arguments in
            if arguments.first == "bootstrap" || arguments.first == "bootout" {
                mutations.append(arguments[0])
                return Data()
            }
            if arguments.first == "print", arguments.last?.hasSuffix(".updates") == true, let old {
                return Data("program = \(old.path)\n\(running ? "pid = 42\n" : "")".utf8)
            }
            throw MacServerError("Could not find service")
        }
        let installed = try fixture.run("install", "--instance", "poll-refresh")
        let payloads = installed.manager.deletingLastPathComponent().deletingLastPathComponent()
        old = payloads.appendingPathComponent(String(repeating: "a", count: 64))
            .appendingPathComponent(MacServerProvenance.managerName)
        _ = try fixture.run("start", "--instance", "poll-refresh")
        XCTAssertEqual(mutations, [])
        running = false
        _ = try fixture.run("start", "--instance", "poll-refresh")
        XCTAssertEqual(mutations, ["bootout", "bootstrap"])
    }

    func testStartupRepairRestoresThePersistentLoginUpdatePoller() throws {
        let live = LiveInstance()
        var runtime = live.runtime
        runtime.coldStart = { live.frontend = $0.executable }
        var bootstraps: [URL] = []
        let fixture = try Fixture(activationRuntime: runtime) { arguments in
            if arguments.first == "bootstrap", let path = arguments.last {
                bootstraps.append(URL(fileURLWithPath: path))
                return Data()
            }
            throw MacServerError("Could not find service")
        }
        _ = try fixture.run("install", "--instance", "login-poll", "--startup", "login")
        _ = try fixture.run("disable", "--instance", "login-poll", "--confirm-stop")
        bootstraps.removeAll()

        let repaired = try fixture.run("repair", "--instance", "login-poll", "--action", "startup")
        XCTAssertTrue(repaired.enabled)
        let job = try XCTUnwrap(bootstraps.first { $0.lastPathComponent.hasSuffix(".updates.plist") })
        XCTAssertEqual(job.deletingLastPathComponent(), fixture.root.appendingPathComponent("LaunchAgents"))
    }

    func testTerminalJobsRunAsInteractiveAndTheUpdatePollerDoesNot() throws {
        let live = LiveInstance()
        var runtime = live.runtime
        runtime.coldStart = { live.frontend = $0.executable }
        var updates: [String: Any]?
        let fixture = try Fixture(activationRuntime: runtime) { arguments in
            guard arguments.first == "bootstrap", let path = arguments.last else {
                throw MacServerError("Could not find service")
            }
            updates = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: URL(fileURLWithPath: path)), format: nil) as? [String: Any]
            return Data()
        }
        let installed = try fixture.run("install", "--instance", "interactive", "--startup", "login")
        XCTAssertNotNil(updates?["StartInterval"])
        XCTAssertNil(updates?["ProcessType"])

        let root = installed.stateDirectory.deletingLastPathComponent()
        let paths = MacServerManager.Paths(instance: installed.instance, owner: try MacServerManager.Owner(name: nil),
            managed: false, root: root, runtime: root.appendingPathComponent("runtime"),
            label: "com.gordonbeeming.myterm.fixture", personalLaunchAgents: fixture.root.appendingPathComponent("LaunchAgents"))
        let supervisor = MacServerSupervisor(paths, launchctl: { _ in throw MacServerError("Could not find service") })
        let manifest = MacServerProvenance.Manifest(schema: 1, version: installed.version, build: installed.build,
            channel: installed.channel, serverSHA256: installed.payloadSHA256,
            managerSHA256: try ApplicationUpdate.digest(installed.manager))
        try supervisor.prepareFutureOwner(executable: installed.executable, manifest: manifest, startup: .login, enabled: true)
        let ownerJob = paths.plist(.login, label: MacServerSupervisor.Role.owner.label(in: paths))
        let definition = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: ownerJob), format: nil) as? [String: Any])
        XCTAssertEqual(definition["ProcessType"] as? String, "Interactive")
    }

    /// Once the supervised owner has left, a numbered one answers on its names too.
    func testAnOwnerAnsweringOnBothNamesIsOneOwnerAndTheSupervisedJobIsLeftStopped() throws {
        let fixture = try Fixture()
        let installed = try fixture.run("install", "--instance", "carried")
        let root = installed.stateDirectory.deletingLastPathComponent()
        let runtime = root.appendingPathComponent("runtime")
        let paths = MacServerManager.Paths(instance: installed.instance, owner: try MacServerManager.Owner(name: nil),
            managed: false, root: root, runtime: runtime, label: "com.gordonbeeming.myterm.fixture",
            personalLaunchAgents: fixture.root.appendingPathComponent("LaunchAgents"))
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])

        // Orphaned, so that it is reaped as soon as it is stopped, as a server is.
        let shell = Process()
        let output = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "/bin/sleep 60 >/dev/null 2>&1 & echo $!"]
        shell.standardOutput = output
        try shell.run()
        shell.waitUntilExit()
        let line = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let pid = try XCTUnwrap(pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        addTeardownBlock { _ = kill(pid, SIGKILL) }

        var commands: [[String]] = []
        var supervisor = MacServerSupervisor(paths, launchctl: { arguments in
            commands.append(arguments)
            if arguments[0] == "print" { throw MacServerError("Could not find service") }
            return Data()
        }, launchdSleep: { _ in })
        supervisor.probe = { url in
            url.lastPathComponent == paths.publicSocket.lastPathComponent || kill(pid, 0) != 0 ? nil
                : url.lastPathComponent.range(of: #"-[2-8]$"#, options: .regularExpression) != nil ? nil : pid
        }

        let peers = try supervisor.peers()
        XCTAssertEqual(peers.first, pid)
        XCTAssertEqual(peers.beside, [])
        XCTAssertEqual(peers.owner, pid)
        XCTAssertTrue(peers.supervisedOwnerCannotStart)
        // What a trial and a rollback compare against.
        let runtimeView = supervisor.activationRuntime(startup: .login, enabled: true)
        XCTAssertEqual(try runtimeView.observe().owner?.pid, pid)

        try supervisor.reconcileInactiveOwner(executable: installed.executable, startup: .login, enabled: true)
        XCTAssertEqual(commands, [])

        let manifest = MacServerProvenance.Manifest(schema: 1, version: installed.version, build: installed.build,
            channel: installed.channel, serverSHA256: installed.payloadSHA256,
            managerSHA256: try ApplicationUpdate.digest(installed.manager))
        // No frontend answers here, so the start ends waiting for one. The owner job is the point.
        XCTAssertThrowsError(try supervisor.start(executable: installed.executable, manifest: manifest,
                                                  startup: .login, persist: true, enable: true))
        let ownerLabel = MacServerSupervisor.Role.owner.label(in: paths)
        XCTAssertFalse(commands.contains { command in
            ["bootstrap", "kickstart"].contains(command[0]) && command.contains { $0.contains(ownerLabel) }
        }, "\(commands)")
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            paths.plist(.login, label: ownerLabel).path), "the definition is still written for the next login")

        commands.removeAll()
        try supervisor.stop(startup: .login, confirmed: true)
        XCTAssertNotEqual(kill(pid, 0), 0)
    }

    func testOwnerBootstrapRetriesAfterTheStaleJobWasRemoved() throws {
        let fixture = try Fixture()
        let installed = try fixture.run("install", "--instance", "owner-retry")
        let owner = try MacServerManager.Owner(name: nil)
        let root = installed.stateDirectory.deletingLastPathComponent()
        let paths = MacServerManager.Paths(instance: installed.instance, owner: owner, managed: false,
            root: root, runtime: root.appendingPathComponent("runtime"), label: "com.gordonbeeming.myterm.fixture",
            personalLaunchAgents: fixture.root.appendingPathComponent("LaunchAgents"))
        let historical = paths.payloads.appendingPathComponent(String(repeating: "a", count: 64))
            .appendingPathComponent(MacServerProvenance.managerName)
        var ownerProgram: URL? = historical
        var frontendRegistered = true
        var bootstrapAttempts = 0
        let supervisor = MacServerSupervisor(paths, launchctl: { arguments in
            switch arguments.first {
            case "print":
                let program = arguments.last?.hasSuffix(".session-owner") == true ? ownerProgram :
                    (frontendRegistered ? installed.manager : nil)
                guard let program else { throw MacServerError("Could not find service") }
                return Data("program = \(program.path)\n".utf8)
            case "bootout":
                ownerProgram = nil
                return Data()
            case "bootstrap":
                bootstrapAttempts += 1
                if bootstrapAttempts == 1 { throw MacServerError("fixture bootstrap failed") }
                ownerProgram = installed.manager
                return Data()
            default:
                throw MacServerError("Unexpected launchd command")
            }
        })
        let manifest = MacServerProvenance.Manifest(schema: 1, version: installed.version, build: installed.build,
            channel: installed.channel, serverSHA256: installed.payloadSHA256,
            managerSHA256: try ApplicationUpdate.digest(installed.manager))
        try supervisor.prepareFutureOwner(executable: installed.executable, manifest: manifest, startup: .login, enabled: true)

        XCTAssertThrowsError(try supervisor.reconcileInactiveOwner(executable: installed.executable, startup: .login, enabled: true))
        XCTAssertNil(ownerProgram)
        try supervisor.reconcileInactiveOwner(executable: installed.executable, startup: .login, enabled: true)
        XCTAssertEqual(ownerProgram, installed.manager)
        ownerProgram = nil
        frontendRegistered = false
        try supervisor.reconcileInactiveOwner(executable: installed.executable, startup: .login, enabled: true)
        XCTAssertEqual(bootstrapAttempts, 2)
    }

    /// launchd keeps the definition it loaded, so a changed frontend definition must be reloaded or
    /// a restart would keep starting the old one. The session owner is never reloaded this way.
    func testChangedFrontendRegistrationIsReloadedAndTheOwnerIsNot() throws {
        let fixture = try Fixture()
        let installed = try fixture.run("install", "--instance", "reload")
        let root = installed.stateDirectory.deletingLastPathComponent()
        let paths = MacServerManager.Paths(instance: installed.instance, owner: try MacServerManager.Owner(name: nil),
            managed: false, root: root, runtime: root.appendingPathComponent("runtime"),
            label: "com.gordonbeeming.myterm.fixture",
            personalLaunchAgents: fixture.root.appendingPathComponent("LaunchAgents"))
        var commands: [String] = []
        var bootstrapFailures = 0
        var bootstrapFailureText = "Bootstrap failed: 5: Input/output error"
        let supervisor = MacServerSupervisor(paths, launchctl: { arguments in
            commands.append(arguments[0])
            if arguments[0] == "print" { throw MacServerError("Could not find service") }
            if arguments[0] == "bootstrap", bootstrapFailures > 0 {
                bootstrapFailures -= 1
                throw MacServerError(bootstrapFailureText)
            }
            return Data()
        }, launchdSleep: { _ in })
        let manifest = MacServerProvenance.Manifest(schema: 1, version: installed.version, build: installed.build,
            channel: installed.channel, serverSHA256: installed.payloadSHA256,
            managerSHA256: try ApplicationUpdate.digest(installed.manager))
        func apply(_ role: MacServerSupervisor.Role, manifest: MacServerProvenance.Manifest,
                   registered: Bool = true, running: Bool = true) throws {
            let plist = paths.plist(.login, label: role.label(in: paths))
            let arguments = try [installed.manager.path, "--service-entry"]
                + supervisor.entryArguments(executable: installed.executable, manifest: manifest, role: role)
            commands.removeAll()
            try supervisor.applyRegistration(plist, arguments: arguments, role: role, persist: true,
                                             isRegistered: registered, isRunning: running)
        }
        let changed = MacServerProvenance.Manifest(schema: 1, version: installed.version, build: installed.build,
            channel: installed.channel, serverSHA256: installed.payloadSHA256,
            managerSHA256: String(repeating: "b", count: 64))

        // Nothing was written yet, so the first registration is new content for a loaded job.
        try apply(.frontend, manifest: manifest)
        XCTAssertEqual(commands, ["bootout", "print", "bootstrap"])
        try apply(.frontend, manifest: manifest)
        XCTAssertEqual(commands, [], "an unchanged definition leaves a running frontend alone")
        try apply(.frontend, manifest: changed)
        XCTAssertEqual(commands, ["bootout", "print", "bootstrap"])
        try apply(.frontend, manifest: changed, running: false)
        XCTAssertEqual(commands, ["kickstart"], "an unchanged definition that is not running is only started")

        try apply(.owner, manifest: manifest)
        try apply(.owner, manifest: changed)
        XCTAssertEqual(commands, [], "a healthy owner keeps its definition and its shells")
        try apply(.owner, manifest: changed, registered: false, running: false)
        XCTAssertEqual(commands, ["bootstrap"])

        // A job still loaded as a daemon is stale even when the file already matches.
        func applyLoaded(_ role: MacServerSupervisor.Role, spawnType: String?) throws {
            let plist = paths.plist(.login, label: role.label(in: paths))
            let arguments = try [installed.manager.path, "--service-entry"]
                + supervisor.entryArguments(executable: installed.executable, manifest: changed, role: role)
            commands.removeAll()
            try supervisor.applyRegistration(plist, arguments: arguments, role: role, persist: true,
                                             isRegistered: true, isRunning: true, loadedSpawnType: spawnType)
        }
        try applyLoaded(.frontend, spawnType: "daemon (3)")
        XCTAssertEqual(commands, ["bootout", "print", "bootstrap"])
        try applyLoaded(.frontend, spawnType: "interactive (4)")
        XCTAssertEqual(commands, [])
        try applyLoaded(.frontend, spawnType: nil)
        XCTAssertEqual(commands, [])
        try applyLoaded(.owner, spawnType: "daemon (3)")
        XCTAssertEqual(commands, [], "the owner is never reloaded, even when stale")

        // launchd can still be tearing the old job down when the new one is bootstrapped.
        bootstrapFailures = 2
        try applyLoaded(.frontend, spawnType: "daemon (3)")
        XCTAssertEqual(commands, ["bootout", "print", "bootstrap", "bootstrap", "bootstrap"])
        bootstrapFailures = 10
        XCTAssertThrowsError(try applyLoaded(.frontend, spawnType: "daemon (3)"),
                             "a reload that cannot load the job must say so")
        bootstrapFailures = 0

        // launchd words the same race differently, and the error only carries its text.
        bootstrapFailureText = "Bootstrap failed: 37: Operation already in progress"
        bootstrapFailures = 2
        try applyLoaded(.frontend, spawnType: "daemon (3)")
        XCTAssertEqual(commands, ["bootout", "print", "bootstrap", "bootstrap", "bootstrap"])
    }

    func testRetiringALegacyOwnerRunsTheSelectedReleasesCommandWithTheWaitedOnPidAndStartTime() async throws {
        final class Calls: @unchecked Sendable {
            let lock = NSLock()
            var runs: [(URL, [String])] = []
        }
        let calls = Calls()
        let selected = URL(fileURLWithPath: "/payloads/new/MyTerm Server.app/Contents/MacOS/myterm-server")
        let socket = URL(fileURLWithPath: "/runtime/terminal.sock")
        let running = LegacyOwner(pid: 4242, startSeconds: 1_700_000_123)
        let owner = BundledLegacyOwner(observe: { running }, prepare: { selected }, publicSocket: socket,
                                       run: { executable, arguments in calls.lock.withLock { calls.runs.append((executable, arguments)) } })

        let found = try await owner.owner()
        XCTAssertEqual(found, running)
        let retirement = try await owner.prepareRetirement(of: running)
        XCTAssertEqual(calls.runs.count, 0, "preparing verifies the release but stops nothing")
        try await retirement.execute()

        XCTAssertEqual(calls.runs.count, 1)
        XCTAssertEqual(calls.runs.first?.0, selected, "the old payload running the owner has no such command")
        XCTAssertEqual(calls.runs.first?.1,
                       ["retire-owner", "/runtime/terminal.sock", "--pid", "4242", "--started", "1700000123"])
    }

    func testNothingRunsWhenTheSelectedReleaseCannotBePreparedForRetirement() async throws {
        final class Ran: @unchecked Sendable { var count = 0 }
        let ran = Ran()
        let owner = BundledLegacyOwner(
            observe: { LegacyOwner(pid: 1, startSeconds: 1) },
            prepare: { throw MacServerError(BundledLegacyOwner.unsupportedRelease) },
            publicSocket: URL(fileURLWithPath: "/runtime/terminal.sock"), run: { _, _ in ran.count += 1 })
        do {
            _ = try await owner.prepareRetirement(of: LegacyOwner(pid: 1, startSeconds: 1))
            XCTFail("An unverified release must not be run")
        } catch {
            XCTAssertEqual(error.localizedDescription,
                           "The installed server release can't restart this older server. Check for a server update, then try again.")
        }
        XCTAssertEqual(ran.count, 0)
    }

    func testOnlyAReleaseThatAnswersExactlyOwnerRetireV1IsRun() throws {
        XCTAssertNoThrow(try BundledLegacyOwner.requireRetireCapability(in: "owner-retire-v1\n"))
        for other in ["", "session-owner-v1\n", "owner-retire-v2\n", "owner-retire-v1\nsession-owner-v1\n"] {
            XCTAssertThrowsError(try BundledLegacyOwner.requireRetireCapability(in: other), other) {
                XCTAssertEqual($0.localizedDescription, BundledLegacyOwner.unsupportedRelease)
            }
        }
    }

    func testPinnedAndOlderServerUpdatesNeverReachTheFrontend() throws {
        let live = LiveInstance()
        let fixture = try Fixture(activationRuntime: live.runtime)
        let pinned = try fixture.run("install", "--instance", "pinned", "--pin", "1.2.3")
        let unpinned = try fixture.run("install", "--instance", "unpinned")
        live.frontend = pinned.executable
        fixture.releaseVersion = "1.2.4"
        XCTAssertThrowsError(try fixture.run("update", "--instance", "pinned", "--automatic")) {
            XCTAssertTrue($0.localizedDescription.contains("disabled"))
        }
        XCTAssertThrowsError(try fixture.run("update", "--instance", "pinned")) {
            XCTAssertTrue($0.localizedDescription.contains("pinned version"))
        }
        fixture.releaseVersion = "1.2.2"
        live.frontend = unpinned.executable
        XCTAssertThrowsError(try fixture.run("update", "--instance", "unpinned")) {
            XCTAssertTrue($0.localizedDescription.contains("newer"))
        }
        XCTAssertTrue(live.selections.isEmpty)
    }

    // The server runs from `MyTerm Server.app` so macOS keys its privacy grants on the bundle
    // identifier and signing team. These cover the layout and launch definition, not the grant.
    func testBundleLayoutHelpersResolveBothLayoutsToTheSamePayloadDirectory() {
        let payload = URL(fileURLWithPath: "/tmp/instance/payloads/" + String(repeating: "a", count: 64))
        let inBundle = MacServerProvenance.serverInBundle(payload: payload)
        XCTAssertEqual(inBundle.path, payload.path + "/MyTerm Server.app/Contents/MacOS/myterm-server")
        XCTAssertTrue(MacServerProvenance.isBundledServer(inBundle))
        XCTAssertFalse(MacServerProvenance.isBundledServer(payload.appendingPathComponent("myterm-server")))
        XCTAssertFalse(MacServerProvenance.isBundledServer(payload.appendingPathComponent("MyTermServerManager")))
        XCTAssertFalse(MacServerProvenance.isBundledServer(
            payload.appendingPathComponent("Other.app/Contents/MacOS/myterm-server")))
        XCTAssertEqual(MacServerProvenance.payloadDirectory(of: inBundle).path, payload.path)
        XCTAssertEqual(MacServerProvenance.payloadDirectory(of: payload.appendingPathComponent("myterm-server")).path, payload.path)
        XCTAssertEqual(MacServerProvenance.manager(beside: inBundle).path, payload.path + "/MyTermServerManager")
        XCTAssertEqual(MacServerProvenance.manager(beside: payload.appendingPathComponent("myterm-server")).path,
                       payload.path + "/MyTermServerManager")
        XCTAssertTrue(MacServerProvenance.isServer(inBundle, in: payload))
        XCTAssertTrue(MacServerProvenance.isServer(payload.appendingPathComponent("myterm-server"), in: payload))
        XCTAssertFalse(MacServerProvenance.isServer(inBundle, in: payload.deletingLastPathComponent()))
    }

    func testEachLayoutIsHeldToItsOwnServerDigest() {
        let manifest = MacServerProvenance.Manifest(schema: 1, version: "1.2.3", build: "1", channel: .stable,
                                                   serverSHA256: "plain", managerSHA256: "manager", serverBundleSHA256: "bundle")
        let payload = URL(fileURLWithPath: "/tmp/payload")
        XCTAssertEqual(manifest.serverDigest(for: payload.appendingPathComponent("myterm-server")), "plain")
        XCTAssertEqual(manifest.serverDigest(for: MacServerProvenance.serverInBundle(payload: payload)), "bundle")
        let legacy = MacServerProvenance.Manifest(schema: 1, version: "1.2.3", build: "1", channel: .stable,
                                                 serverSHA256: "plain", managerSHA256: "manager")
        // A release without the bundle can never satisfy a bundle path.
        XCTAssertEqual(legacy.serverDigest(for: MacServerProvenance.serverInBundle(payload: payload)), "")
    }

    func testManifestWithoutTheBundleDigestStillDecodesAndEncodesCompatibly() throws {
        let legacy = Data(#"{"schema":1,"version":"1.2.3","build":"1","channel":"stable","serverSHA256":"a","managerSHA256":"b"}"#.utf8)
        let decoded = try JSONDecoder().decode(MacServerProvenance.Manifest.self, from: legacy)
        XCTAssertNil(decoded.serverBundleSHA256)
        let current = Data(#"{"schema":1,"version":"1.2.3","build":"1","channel":"stable","serverSHA256":"a","managerSHA256":"b","serverBundleSHA256":"c"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(MacServerProvenance.Manifest.self, from: current).serverBundleSHA256, "c")
    }

    func testBundledReleaseInstallsAndRunsTheServerFromItsBundle() throws {
        let fixture = try Fixture(bundleServerBytes: Fixture.bundleServerBytes)
        let installed = try fixture.run("install", "--instance", "bundle", "--startup", "manual")
        let payload = installed.manager.deletingLastPathComponent()

        XCTAssertEqual(installed.executable, MacServerProvenance.serverInBundle(payload: payload))
        XCTAssertTrue(MacServerProvenance.isBundledServer(installed.executable))
        XCTAssertEqual(try Data(contentsOf: installed.executable), Fixture.bundleServerBytes)
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("Contents", isDirectory: true)
            .deletingLastPathComponent().appendingPathComponent("MyTerm Server.app/Contents/Info.plist")), Data("info".utf8))
        // A manager from an older release that launchd still has loaded looks for this name when
        // its owner restarts, so the standalone copy stays beside the bundle.
        XCTAssertEqual(try Data(contentsOf: payload.appendingPathComponent("myterm-server")), Fixture.serverBytes)
        XCTAssertEqual(try MacServerProvenance.installedServer(in: payload), installed.executable)
        XCTAssertEqual(try fixture.run("status", "--instance", "bundle").executable, installed.executable)
    }

    func testBundledPayloadIsPrivateAtEveryLevelAndRunsAfterTheSourceIsRemoved() throws {
        let fixture = try Fixture(bundleServerBytes: Fixture.bundleServerBytes)
        let installed = try fixture.run("install", "--instance", "private", "--startup", "manual")
        try FileManager.default.removeItem(at: fixture.app)

        let bundle = MacServerProvenance.payloadDirectory(of: installed.executable)
            .appendingPathComponent("MyTerm Server.app")
        var modes: [String: mode_t] = [:]
        let entries = try XCTUnwrap(FileManager.default.enumerator(at: bundle, includingPropertiesForKeys: nil))
        for case let url as URL in entries + [bundle] {
            var info = stat()
            XCTAssertEqual(lstat(url.path, &info), 0)
            modes[url.lastPathComponent] = info.st_mode & 0o777
            XCTAssertEqual(info.st_uid, getuid(), url.path)
        }
        XCTAssertEqual(modes["myterm-server"], 0o700)
        XCTAssertEqual(modes["MacOS"], 0o700)
        XCTAssertEqual(modes["Info.plist"], 0o600)
        XCTAssertEqual(modes["MyTerm Server.app"], 0o700)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: installed.executable.path))
    }

    func testRepairRestoresATamperedServerBundleOnlyFromTheMatchingRelease() throws {
        let fixture = try Fixture(bundleServerBytes: Fixture.bundleServerBytes)
        let installed = try fixture.run("install", "--instance", "tamper", "--startup", "manual")
        try Data("tampered".utf8).write(to: installed.executable)

        let repaired = try fixture.run("repair", "--instance", "tamper", "--action", "payload")

        XCTAssertEqual(repaired.executable, installed.executable)
        XCTAssertEqual(try Data(contentsOf: repaired.executable), Fixture.bundleServerBytes)
        var info = stat()
        XCTAssertEqual(stat(repaired.executable.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    func testLaunchDefinitionPointsAtTheBundledExecutableAndItsDigest() throws {
        let fixture = try Fixture(bundleServerBytes: Fixture.bundleServerBytes)
        let installed = try fixture.run("install", "--instance", "launch", "--startup", "manual")
        let manifest = MacServerProvenance.Manifest(
            schema: 1, version: "1.2.3", build: "1", channel: .stable, serverSHA256: "0", managerSHA256: "0",
            serverBundleSHA256: try ApplicationUpdate.digest(installed.executable))
        let owner = try MacServerManager.Owner(name: nil)
        let paths = MacServerManager.Paths(instance: "launch", owner: owner, managed: false,
                                           root: installed.stateDirectory.deletingLastPathComponent(),
                                           runtime: installed.stateDirectory.deletingLastPathComponent(),
                                           label: "com.gordonbeeming.myterm.local-terminal.launch")
        let supervisor = MacServerSupervisor(paths, launchctl: { _ in throw MacServerError("Could not find service") })

        let arguments = try supervisor.entryArguments(executable: installed.executable, manifest: manifest, role: .frontend)

        XCTAssertEqual(arguments[0], installed.executable.path)
        XCTAssertTrue(arguments[0].hasSuffix("/MyTerm Server.app/Contents/MacOS/myterm-server"))
        XCTAssertEqual(arguments[4], manifest.serverBundleSHA256)
        XCTAssertEqual(MacServerProvenance.manager(beside: installed.executable), installed.manager)
    }

    func testReceiptWrittenWithoutTheBundleKeepsResolvingTheStandaloneServer() throws {
        let fixture = try Fixture(bundleServerBytes: Fixture.bundleServerBytes)
        let installed = try fixture.run("install", "--instance", "migrate", "--startup", "manual")
        let payload = MacServerProvenance.payloadDirectory(of: installed.executable)
        let withoutBundle = MacServerProvenance.Manifest(
            schema: 1, version: "1.2.3", build: "1", channel: .stable,
            serverSHA256: installed.payloadSHA256, managerSHA256: "0")

        // The directory now holds both layouts. Which one runs follows the manifest selected.
        XCTAssertEqual(try MacServerProvenance.installedServer(in: payload, manifest: withoutBundle),
                       payload.appendingPathComponent("myterm-server"))
        XCTAssertEqual(try MacServerProvenance.installedServer(in: payload, manifest: nil), installed.executable)
    }

    func testAdditiveBundleMigrationOfTheSameReleaseIsAcceptedAndNothingElseIs() throws {
        let plain = MacServerProvenance.Manifest(schema: 1, version: "1.2.3", build: "7", channel: .stable,
                                                serverSHA256: "a", managerSHA256: "b")
        let bundled = MacServerProvenance.Manifest(schema: 1, version: "1.2.3", build: "7", channel: .stable,
                                                  serverSHA256: "a", managerSHA256: "b", serverBundleSHA256: "c")
        XCTAssertTrue(bundled.addsServerBundle(to: plain))
        XCTAssertFalse(plain.addsServerBundle(to: bundled))
        XCTAssertFalse(bundled.addsServerBundle(to: bundled))
        let rebuilt = MacServerProvenance.Manifest(schema: 1, version: "1.2.3", build: "7", channel: .stable,
                                                  serverSHA256: "z", managerSHA256: "b", serverBundleSHA256: "c")
        XCTAssertFalse(rebuilt.addsServerBundle(to: plain))
        // Same version and build, so only the additive rule lets an explicit update through.
        XCTAssertNoThrow(try MacServerActivation.checkPolicy(
            current: plain, candidate: bundled, automatic: false, automaticAllowed: true, pin: "1.2.3", explicitChannel: .stable))
        XCTAssertThrowsError(try MacServerActivation.checkPolicy(
            current: plain, candidate: rebuilt, automatic: false, automaticAllowed: true, pin: "1.2.3", explicitChannel: .stable))
    }

    func testLoginOwnerAndFrontendEntriesBothNameTheBundle() throws {
        let fixture = try Fixture(bundleServerBytes: Fixture.bundleServerBytes)
        let installed = try fixture.run("install", "--instance", "owner", "--startup", "manual")
        let manifest = MacServerProvenance.Manifest(
            schema: 1, version: "1.2.3", build: "1", channel: .stable, serverSHA256: installed.payloadSHA256,
            managerSHA256: "0", serverBundleSHA256: try ApplicationUpdate.digest(installed.executable))
        let owner = try MacServerManager.Owner(name: nil)
        let root = installed.stateDirectory.deletingLastPathComponent()
        let paths = MacServerManager.Paths(instance: "owner", owner: owner, managed: false, root: root, runtime: root,
                                           label: "com.gordonbeeming.myterm.local-terminal.owner")
        let supervisor = MacServerSupervisor(paths, launchctl: { _ in throw MacServerError("Could not find service") })

        let ownerEntry = try supervisor.entryArguments(executable: installed.executable, manifest: manifest, role: .owner)
        let frontendEntry = try supervisor.entryArguments(executable: installed.executable, manifest: manifest, role: .frontend)

        // A login owner's loaded manager keeps the arguments it started with, so it names the bundle.
        let payload = MacServerProvenance.payloadDirectory(of: installed.executable)
        XCTAssertEqual(ownerEntry[0], installed.executable.path)
        XCTAssertEqual(ownerEntry[4], manifest.serverBundleSHA256)
        XCTAssertEqual(frontendEntry[0], installed.executable.path)
        XCTAssertEqual(frontendEntry[4], manifest.serverBundleSHA256)
        XCTAssertEqual(try MacServerProvenance.bundledCounterpart(of: payload.appendingPathComponent("myterm-server")),
                       installed.executable)
        XCTAssertNil(try MacServerProvenance.bundledCounterpart(of: installed.executable))
    }

    func testBundlePayloadRecordsTheDigestAManagedOwnerMustMatch() throws {
        let fixture = try Fixture(bundleServerBytes: Fixture.bundleServerBytes)
        let installed = try fixture.run("install", "--instance", "record", "--startup", "manual")
        let payload = MacServerProvenance.payloadDirectory(of: installed.executable)

        XCTAssertEqual(try MacServerProvenance.serverBundleDigest(in: payload, owner: getuid()),
                       try ApplicationUpdate.digest(installed.executable))
        let record = payload.appendingPathComponent(MacServerProvenance.serverBundleRecordName)
        try Data(#"{"sha256":"nope"}"#.utf8).write(to: record)
        XCTAssertThrowsError(try MacServerProvenance.serverBundleDigest(in: payload, owner: getuid()))
        try FileManager.default.removeItem(at: record)
        XCTAssertThrowsError(try MacServerProvenance.serverBundleDigest(in: payload, owner: getuid()))
    }

    func testAMissingBundleWithItsRecordIsStillTheSelectedServer() throws {
        let fixture = try Fixture(bundleServerBytes: Fixture.bundleServerBytes)
        let installed = try fixture.run("install", "--instance", "gone", "--startup", "manual")
        let payload = MacServerProvenance.payloadDirectory(of: installed.executable)
        let standalone = payload.appendingPathComponent("myterm-server")
        try FileManager.default.removeItem(at: payload.appendingPathComponent("MyTerm Server.app"))

        // The record says this release selected the bundle, so the caller must fail rather than
        // fall back to the standalone copy that is still there.
        XCTAssertEqual(try MacServerProvenance.bundledCounterpart(of: standalone), installed.executable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installed.executable.path))
        try FileManager.default.removeItem(at: payload.appendingPathComponent(MacServerProvenance.serverBundleRecordName))
        XCTAssertNil(try MacServerProvenance.bundledCounterpart(of: standalone))
    }

    func testOwnerEntryNamesTheBundleForLoginOwnersAndTheStandaloneOnlyForManagedOnes() throws {
        let fixture = try Fixture(bundleServerBytes: Fixture.bundleServerBytes)
        let installed = try fixture.run("install", "--instance", "login", "--startup", "manual")
        let manifest = MacServerProvenance.Manifest(
            schema: 1, version: "1.2.3", build: "1", channel: .stable, serverSHA256: installed.payloadSHA256,
            managerSHA256: "0", serverBundleSHA256: try ApplicationUpdate.digest(installed.executable))
        let owner = try MacServerManager.Owner(name: nil)
        let root = installed.stateDirectory.deletingLastPathComponent()
        func entry(managed: Bool) throws -> [String] {
            let paths = MacServerManager.Paths(instance: "login", owner: owner, managed: managed, root: root, runtime: root,
                                               label: "com.gordonbeeming.myterm.local-terminal.login")
            let supervisor = MacServerSupervisor(paths, launchctl: { _ in throw MacServerError("Could not find service") })
            return try supervisor.entryArguments(executable: installed.executable, manifest: manifest, role: .owner)
        }

        XCTAssertEqual(try entry(managed: false)[0], installed.executable.path)
        XCTAssertTrue(try entry(managed: true)[0].hasSuffix("/myterm-server"))
        XCTAssertFalse(try entry(managed: true)[0].contains("MyTerm Server.app"))
    }

    func testColdTrialOnlyAcceptsAFrontendWhoseOwnerRunsTheCandidate() throws {
        let runtime = MacServerActivation.Runtime(
            observe: { .init(frontend: nil, owner: nil) }, ownerHasExited: { _ in true }, preflight: { _, _ in },
            select: { _, _, _ in }, coldStart: nil, retireColdJobs: { _, _ in })
        let activation = MacServerActivation(file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                             uid: getuid(), runtime: runtime, verify: { _ in }, commit: { _ in })
        let candidate = MacServerActivation.Generation(executable: URL(fileURLWithPath: "/payloads/new/myterm-server"), manifest: nil)
        let owner = MacServerActivation.Owner(pid: 10, startSeconds: 1, startMicroseconds: 1)
        func live(ownerRuns: String?) -> MacServerActivation.Live {
            .init(frontend: candidate.executable, owner: owner, ownerExecutable: ownerRuns.map { URL(fileURLWithPath: $0) })
        }

        XCTAssertTrue(activation.ownerRuns(candidate, live(ownerRuns: "/payloads/new/myterm-server")))
        // An owner restarted from the previous receipt must not let the new frontend commit.
        XCTAssertFalse(activation.ownerRuns(candidate, live(ownerRuns: "/payloads/old/myterm-server")))
        XCTAssertTrue(activation.ownerRuns(candidate, live(ownerRuns: nil)))
    }

    func testAReceiptThatNamesTheBundleNeverFallsBackToTheStandaloneCopy() throws {
        let fixture = try Fixture(bundleServerBytes: Fixture.bundleServerBytes)
        let installed = try fixture.run("install", "--instance", "loud", "--startup", "manual")
        let payload = MacServerProvenance.payloadDirectory(of: installed.executable)
        let manifest = MacServerProvenance.Manifest(
            schema: 1, version: "1.2.3", build: "1", channel: .stable, serverSHA256: installed.payloadSHA256,
            managerSHA256: "0", serverBundleSHA256: "c")
        try FileManager.default.removeItem(at: payload.appendingPathComponent("MyTerm Server.app"))

        let resolved = try MacServerProvenance.installedServer(in: payload, manifest: manifest)

        XCTAssertEqual(resolved, MacServerProvenance.serverInBundle(payload: payload))
        XCTAssertFalse(FileManager.default.fileExists(atPath: resolved.path))
    }

    private final class LiveInstance {
        var frontend: URL?
        var frontendDuringPreflight: [URL?] = []
        var selections: [URL] = []
        var unavailable = false
        var ownerExited = false
        var generationsExited = true
        var owner = MacServerActivation.Owner(pid: 1701, startSeconds: 1234, startMicroseconds: 56)

        var runtime: MacServerActivation.Runtime {
            .init(observe: { .init(frontend: self.frontend, owner: self.ownerExited ? nil : self.owner) },
                  ownerHasExited: { recorded in self.ownerExited || self.owner != recorded }, preflight: { _, owner in
                      XCTAssertEqual(owner, self.owner)
                      self.frontendDuringPreflight.append(self.frontend)
                      if self.unavailable && self.frontend == nil { throw MacServerError("fixture preflight failed") }
                  },
                  select: { generation, _, owner in
                      XCTAssertEqual(owner, self.owner)
                      self.selections.append(generation.executable)
                      if self.unavailable {
                          self.frontend = nil
                          throw MacServerError("fixture readiness timed out")
                      }
                      self.frontend = generation.executable
                  }, retireColdJobs: { _, _ in
                      if !self.generationsExited { throw MacServerError("fixture startup has not exited") }
                  })
        }
    }

    private final class Fixture {
        static let serverBytes = Data("server fixture".utf8)
        static let managerBytes = Data("manager fixture".utf8)
        final class Release {
            var version = "1.2.3"
            var serverHash: String?
        }
        let release = Release()
        var releaseVersion: String {
            get { release.version }
            set { release.version = newValue }
        }
        let root: URL
        let app: URL
        let server: URL
        let cli: MacServerManager

        static let bundleServerBytes = Data("bundle server fixture".utf8)
        var bundledServer: URL { app.appendingPathComponent("Contents/Helpers/MyTerm Server.app/Contents/MacOS/myterm-server") }

        init(serverBytes: Data = serverBytes, bundleServerBytes: Data? = nil,
             activationRuntime: MacServerActivation.Runtime? = nil,
             commands: Commands? = nil,
             launchctl: @escaping ([String]) throws -> Data = { _ in
            throw MacServerError("Could not find service")
        }) throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let app = root.appendingPathComponent("myterm.app")
            let binaries = app.appendingPathComponent("Contents/MacOS")
            try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
            let server = binaries.appendingPathComponent("myterm-server")
            let manager = binaries.appendingPathComponent("MyTermServerManager")
            try serverBytes.write(to: server)
            try Self.managerBytes.write(to: manager)
            let hash = try ApplicationUpdate.digest(server)
            let managerHash = try ApplicationUpdate.digest(manager)
            var bundleHash: String?
            if let bundleServerBytes {
                let bundle = app.appendingPathComponent("Contents/Helpers/MyTerm Server.app/Contents")
                try FileManager.default.createDirectory(at: bundle.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Resources"), withIntermediateDirectories: true)
                let inner = bundle.appendingPathComponent("MacOS/myterm-server")
                try bundleServerBytes.write(to: inner)
                XCTAssertEqual(chmod(inner.path, 0o755), 0)
                try Data("info".utf8).write(to: bundle.appendingPathComponent("Info.plist"))
                try Data("icon".utf8).write(to: bundle.appendingPathComponent("Resources/MyTerm.icns"))
                bundleHash = try ApplicationUpdate.digest(inner)
            }
            self.root = root
            self.app = app
            self.server = server
            self.cli = MacServerManager(context: .init(personalRoot: root.appendingPathComponent("instances"),
                                                       personalLaunchAgents: root.appendingPathComponent("LaunchAgents"),
                                                       runtimeRoot: root, bundledApp: app,
                                                       activationRuntime: activationRuntime, checkActivationCredentials: false,
                                                       launchctl: launchctl,
                                                       runServer: { server, arguments, _, line in
                                                           guard let commands else { throw MacServerError("No command was expected.") }
                                                           commands.ran.append((server, arguments))
                                                           commands.prints.forEach { line?($0) }
                                                           return commands.status
                                                       },
                                                       tell: { commands?.told.append($0) },
                                                       invokedAs: "/Applications/myterm.app/Contents/MacOS/MyTermServerManager"),
                                        verifySource: { [release] _ in
                                            .init(schema: 1, version: release.version, build: "1", channel: .stable,
                                                  serverSHA256: release.serverHash ?? hash, managerSHA256: managerHash,
                                                  serverBundleSHA256: bundleHash)
                                        }, verifyInstalled: { _, _ in })
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func run(_ args: String...) throws -> MacServerManager.Status {
            let response = try cli.execute(args)
            let output = try XCTUnwrap(response)
            return try JSONDecoder().decode(MacServerManager.Status.self, from: output)
        }
    }
}
