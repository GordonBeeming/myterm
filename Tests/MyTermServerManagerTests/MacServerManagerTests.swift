import Darwin
import Foundation
import XCTest
@testable import MyTermUpdating

final class MacServerManagerTests: XCTestCase {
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
                XCTAssertTrue($0.localizedDescription.contains("session owner"))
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

    private final class Fixture {
        static let serverBytes = Data("server fixture".utf8)
        static let managerBytes = Data("manager fixture".utf8)
        final class Release { var version = "1.2.3" }
        let release = Release()
        var releaseVersion: String {
            get { release.version }
            set { release.version = newValue }
        }
        let root: URL
        let app: URL
        let server: URL
        let cli: MacServerManager

        init(serverBytes: Data = serverBytes, launchctl: @escaping ([String]) throws -> Data = { _ in
            throw MacServerError("Could not find service")
        }) throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let app = root.appendingPathComponent("myterm.app")
            let binaries = app.appendingPathComponent("Contents/MacOS")
            try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
            let server = binaries.appendingPathComponent("myterm-local-terminal")
            let manager = binaries.appendingPathComponent("MyTermServerManager")
            try serverBytes.write(to: server)
            try Self.managerBytes.write(to: manager)
            let hash = try ApplicationUpdate.digest(server)
            let managerHash = try ApplicationUpdate.digest(manager)
            self.root = root
            self.app = app
            self.server = server
            self.cli = MacServerManager(context: .init(personalRoot: root.appendingPathComponent("instances"),
                                                       runtimeRoot: root, bundledApp: app, launchctl: launchctl),
                                        verifySource: { [release] _ in
                                            .init(schema: 1, version: release.version, build: "1", channel: .stable,
                                                  serverSHA256: hash, managerSHA256: managerHash)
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
