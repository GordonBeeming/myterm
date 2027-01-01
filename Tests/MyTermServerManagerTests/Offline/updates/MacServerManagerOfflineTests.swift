import Darwin
import Foundation
import MyTermContinuity
import SQLite3
import XCTest
@testable import MyTermUpdating

final class MacServerManagerOfflineTests: MacServerManagerTestCase {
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
}
