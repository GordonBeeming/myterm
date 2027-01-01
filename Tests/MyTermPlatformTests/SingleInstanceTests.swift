import Foundation
import XCTest
@testable import MyTermPlatform

final class SingleInstanceTests: XCTestCase {
    func testCompetingCoordinatorsShareOneLockPerProfile() throws {
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("si-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = SingleInstanceConfiguration(profile: "development", directory: directory)
        let first = SingleInstanceCoordinator(configuration: configuration)
        let second = SingleInstanceCoordinator(configuration: configuration)
        let lease = try XCTUnwrap(try first.acquire())
        XCTAssertNil(try second.acquire())
        lease.stop()
        XCTAssertNotNil(try second.acquire())
    }

    func testDevelopmentAndProductionProfilesDoNotCollide() throws {
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("si-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dev = SingleInstanceCoordinator(configuration: .init(profile: "development", directory: directory.appendingPathComponent("development")))
        let prod = SingleInstanceCoordinator(configuration: .init(profile: "production", directory: directory.appendingPathComponent("production")))
        XCTAssertNotNil(try dev.acquire())
        XCTAssertNotNil(try prod.acquire())
    }

    func testLockSymlinkIsRejected() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("si-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("unrelated")
        try Data("preserve".utf8).write(to: target)
        let config = SingleInstanceConfiguration(profile: "test", directory: directory)
        try FileManager.default.createSymbolicLink(at: config.lockURL, withDestinationURL: target)
        XCTAssertThrowsError(try SingleInstanceCoordinator(configuration: config).acquire())
        XCTAssertEqual(try Data(contentsOf: target), Data("preserve".utf8))
    }

    func testSameProfileDifferentDataDirectoriesUseDifferentEndpoints() {
        let first = SingleInstanceConfiguration(profile: "dev", directory: URL(fileURLWithPath: "/tmp/first"))
        let second = SingleInstanceConfiguration(profile: "dev", directory: URL(fileURLWithPath: "/tmp/second"))
        XCTAssertNotEqual(first.socketURL, second.socketURL)
        XCTAssertLessThan(first.socketURL.path.utf8.count, 104)
    }
}
