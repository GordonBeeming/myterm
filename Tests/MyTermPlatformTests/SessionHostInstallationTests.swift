import Darwin
import Foundation
import XCTest
@testable import MyTermContinuity
@testable import MyTermPlatform

/// What `SessionHostInstallationTests` and `SessionHostInstallationOfflineTests` share.
class SessionHostInstallationTestCase: XCTestCase {
    static func makeNamespace() throws -> URL {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try SessionHostSocket.prepareDirectory(namespace)
        return namespace
    }

    static func helperExecutable() throws -> URL {
        var directory = Bundle(for: Self.self).bundleURL
        for _ in 0..<6 {
            let candidate = directory.appendingPathComponent("MyTermSessionHost")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            directory.deleteLastPathComponent()
        }
        throw XCTSkip("The MyTermSessionHost build product is unavailable.")
    }
}

final class SessionHostInstallationTests: SessionHostInstallationTestCase {
    @MainActor
    func testOneVerifiedCopyIsInstalledPerBuildAndATamperedCopyIsReplaced() throws {
        let helper = try Self.helperExecutable()
        let namespace = try Self.makeNamespace()
        defer { try? FileManager.default.removeItem(at: namespace) }
        let verifier = try SessionHostServerAuthentication(environment: PersistentTerminalTestEnvironment.make(),
                                                           helperURL: helper)
        let first = try SessionHostInstallation.stableHelper(for: helper, namespace: namespace, verifier: verifier)
        let second = try SessionHostInstallation.stableHelper(for: helper, namespace: namespace, verifier: verifier)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.deletingLastPathComponent().lastPathComponent,
                       try SessionHostInstallation.codeDirectoryHash(of: helper))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: first.deletingLastPathComponent().path),
                       ["MyTermSessionHost"], "A staged copy must never be left beside the installed helper")

        try Data("not a helper".utf8).write(to: first)
        let repaired = try SessionHostInstallation.stableHelper(for: helper, namespace: namespace, verifier: verifier)
        XCTAssertEqual(repaired, first)
        XCTAssertNoThrow(try verifier.validateExecutable(repaired))
    }

    @MainActor
    func testAdHocHelperInsideAnAppBundleRunsInPlaceToFindItsController() throws {
        let helper = try Self.helperExecutable()
        XCTAssertNil(try SessionHostInstallation.teamIdentifier(of: helper), "The fixture must be an ad-hoc build")
        let namespace = try Self.makeNamespace()
        defer { try? FileManager.default.removeItem(at: namespace) }
        let bundled = namespace.appendingPathComponent("MyTerm Dev.app/Contents/MacOS/MyTermSessionHost")
        try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: helper, to: bundled)
        let verifier = try SessionHostServerAuthentication(environment: PersistentTerminalTestEnvironment.make(),
                                                           helperURL: helper)
        XCTAssertEqual(try SessionHostInstallation.stableHelper(for: bundled, namespace: namespace, verifier: verifier), bundled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.appendingPathComponent("session-hosts").path))
    }
}
