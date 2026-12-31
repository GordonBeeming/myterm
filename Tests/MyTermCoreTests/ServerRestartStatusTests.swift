import Foundation
import XCTest
@testable import MyTermCore

final class ServerRestartStatusTests: XCTestCase {
    private func decode(_ json: String) throws -> ServerRestartStatus {
        try JSONDecoder().decode(ServerRestartStatus.self, from: Data(json.utf8))
    }

    /// The server's tests read this same file, so the two sides cannot drift apart.
    func testTheSharedSampleReplyDecodes() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Services/local-terminal/tests/fixtures/restart-status.json")
        let status = try JSONDecoder().decode(ServerRestartStatus.self, from: Data(contentsOf: fixture))

        XCTAssertEqual(status.busy, 2)
        XCTAssertEqual(status.agentsTotal, 2)
        XCTAssertEqual(status.resumesTotal, 5)
        XCTAssertEqual(status.agents?.map(\.activity), [.working, .awaitingInput])
        XCTAssertEqual(status.agents?.first?.session, UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff"))
        XCTAssertEqual(status.agents?.map(\.forSeconds), [240, 720])
        XCTAssertEqual(status.agents?.map(\.quietSeconds), [3, 700])
        XCTAssertEqual(status.agents?.map(\.resumable), [true, false])
        XCTAssertEqual(status.resumes?.map(\.state), [.waiting, .resuming, .waitingForNetwork, .back, .failed])
        XCTAssertEqual(status.resumes?.last?.reason, .folderMissing)
    }

    func testAReplyFromAnOlderServerHasNoListsRatherThanEmptyOnes() throws {
        let status = try decode(#"{"state":"waiting","busy":1}"#)
        XCTAssertNil(status.agents)
        XCTAssertNil(status.resumes)
        XCTAssertNil(status.agentsTotal)
        XCTAssertNil(status.resumesTotal)
    }

    func testUnknownWordsBecomeNeutralAndABrokenEntryCostsOnlyItself() throws {
        let status = try decode(#"""
        {"state":"none","busy":1,
         "agents":[{"session":"not-a-uuid","activity":"working","forSeconds":1,"quietSeconds":1,"resumable":true},
                   {"session":"00112233-4455-6677-8899-aabbccddeeff","activity":"dreaming","forSeconds":1,"quietSeconds":1,"resumable":true},
                   7],
         "resumes":[{"session":"00112233-4455-6677-8899-aabbccddeeff","state":"failed","reason":"gremlins"},
                    {"session":"11112233-4455-6677-8899-aabbccddeeff","state":"pondering"},
                    {"state":"back"}]}
        """#)
        XCTAssertEqual(status.agents?.map(\.activity), [.unknown])
        XCTAssertEqual(status.resumes?.map(\.state), [.failed, .unknown])
        XCTAssertEqual(status.resumes?.first?.reason, .unknown)
    }
}
