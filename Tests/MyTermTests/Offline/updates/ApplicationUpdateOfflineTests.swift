import Foundation
import Darwin
import XCTest
import MyTermCore
@testable import MyTermUpdating

@MainActor
final class ApplicationUpdateOfflineTests: ApplicationUpdateTestCase {
    /// LaunchServices success alone cannot commit a build that never acknowledges startup.
    func testMissingStartupAcknowledgementRollsBackAppAndConfiguration() throws {
        let plan = try fixture()
        let workspace = plan.configurationDirectory.appendingPathComponent("workspace-state.json")
        let original = try Data(contentsOf: workspace)
        XCTAssertThrowsError(try ApplicationUpdate.apply(plan, validateBundle: { _, _, _ in }, preflight: { _ in }, launch: { _ in
            try Data("failed beta startup changed state".utf8).write(to: workspace)
            throw ApplicationUpdateError.startupFailed("Injected missing startup acknowledgement")
        }))
        XCTAssertEqual(try String(contentsOf: plan.target.appendingPathComponent("version.txt"), encoding: .utf8), plan.sourceVersion)
        XCTAssertEqual(try Data(contentsOf: workspace), original)
        XCTAssertEqual(UserDefaults.standard.persistentDomain(forName: plan.preferencesDomain)?["updates.selectedChannel"] as? String, "stable")
        XCTAssertNil(UpdateStartupTrial.activeManifest(in: plan.configurationDirectory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.directory.appendingPathComponent("failed-configuration.json").path))
    }

    /// A hung verification tool must leave the app usable instead of blocking an update forever.
    func testVerificationCommandHasABoundedDeadline() {
        let started = ContinuousClock.now
        XCTAssertThrowsError(try ApplicationUpdate.run("/bin/sh", ["-c", "exec /bin/sleep 20"], timeout: 0.1))
        XCTAssertLessThan(started.duration(to: .now), .seconds(12))
    }

    /// The exit watcher observes the actual process event rather than treating permissions as exit.
    func testExitWatcherObservesChildAndDoesNotAcceptATimeout() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["20"]
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        XCTAssertThrowsError(try ApplicationUpdate.waitForExit(child.processIdentifier, seconds: 0))
        XCTAssertTrue(child.isRunning)
        child.terminate()
        try ApplicationUpdate.waitForExit(child.processIdentifier, seconds: 2)
        child.waitUntilExit()
        XCTAssertFalse(child.isRunning)
    }
}
