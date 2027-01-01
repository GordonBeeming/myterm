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
        XCTAssertEqual(status.resumesTotal, 6)
        XCTAssertEqual(status.agents?.map(\.activity), [.working, .awaitingInput])
        XCTAssertEqual(status.agents?.first?.session, UUID(uuidString: "00112233-4455-6677-8899-aabbccddeeff"))
        XCTAssertEqual(status.agents?.map(\.forSeconds), [240, 720])
        XCTAssertEqual(status.agents?.map(\.quietSeconds), [3, 700])
        XCTAssertEqual(status.agents?.map(\.resumable), [true, false])
        XCTAssertEqual(status.resumes?.map(\.state), [.waiting, .resuming, .waitingForNetwork, .back, .failed, .back])
        XCTAssertEqual(status.resumes?.map(\.reason), [nil, nil, nil, nil, .folderMissing, nil])
        XCTAssertEqual(status.resumes?.map(\.losses), [[], [], [], [], [], [.permissionMode]])
    }

    func testTheSharedListOfWhatIsStillOnAnEarlierVersionDecodes() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Services/local-terminal/tests/fixtures/restart-held.json")
        let status = try JSONDecoder().decode(ServerRestartStatus.self, from: Data(contentsOf: fixture))

        XCTAssertEqual(status.held?.map { ServerStayingReason(code: $0.staying) },
                       [.inputUnknown, .programRunning, .other, .moving])
        XCTAssertEqual(status.held?.map(\.heldBy), ["1.9.38", "1.9.38", nil, "1.9.38"])
        XCTAssertEqual(status.heldTotal, 4)
        XCTAssertEqual(status.held?.first?.session, UUID(uuidString: "11111111-1111-4111-8111-111111111111"))
        XCTAssertEqual(status.heldConversations?.map(\.id), ["conversation-a", "conversation-b"])
        XCTAssertEqual(status.heldConversations?.map { ServerStayingReason(code: $0.staying) },
                       [.awaitingInput, .unchecked])
    }

    func testEveryReasonCodeReadsAsASentenceAndOnlyUnsentTextCanBeSkipped() {
        let codes = ["working", "awaitingInput", "programRunning", "backgroundJobs", "recentInput", "inputUnknown",
                     "notResumable", "screenIncomplete", "folderMissing", "noRoom", "lowSpace", "clientConnected",
                     "stopping", "supervised", "unknown", "launchOptions", "permissionMode", "pluginMissing",
                     "backgroundUnknown"]
        let reasons = codes.map { ServerStayingReason(code: $0) }
        XCTAssertFalse(reasons.contains(.other))
        XCTAssertEqual(Set(reasons.map(\.sentence)).count, codes.count)
        XCTAssertEqual(zip(codes, reasons).filter { $0.1.canMoveNow }.map(\.0),
                       ["recentInput", "inputUnknown", "screenIncomplete"])
        XCTAssertEqual(ServerStayingReason(code: "aCodeFromLater").sentence, "Still in use.")
        XCTAssertEqual(ServerStayingReason(code: "unknown").sentence, "Can’t check right now.")
        XCTAssertFalse(ServerStayingReason(code: "aCodeFromLater").canMoveNow)
    }

    func testAServerWithNoSuchListIsNotTheSameAsAnEmptyOne() throws {
        XCTAssertNil(try decode(#"{"state":"none","busy":0}"#).held)
        XCTAssertEqual(try decode(#"{"state":"none","busy":0,"held":[]}"#).held, [])
        let mixed = #"{"state":"none","busy":0,"held":[{"session":"nonsense"},{"session":"11111111-1111-4111-8111-111111111111"}]}"#
        XCTAssertEqual(try decode(mixed).held?.count, 1)
    }

    func testAMoveRequestSaysOnlyWhatWasAsked() throws {
        func json(_ request: ServerMoveRequest) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return String(decoding: try encoder.encode(request), as: UTF8.self)
        }
        let session = try XCTUnwrap(UUID(uuidString: "11111111-1111-4111-8111-111111111111"))
        XCTAssertEqual(try json(.all), #"{"all":true}"#)
        XCTAssertEqual(try json(.session(session)), #"{"sessions":["11111111-1111-4111-8111-111111111111"]}"#)
        XCTAssertEqual(try json(.conversation("c1")), #"{"conversations":["c1"]}"#)
        let refused = try JSONDecoder().decode(ServerMoveAnswer.self, from: Data(
            #"{"sessions":[{"id":"a","staying":"working"}],"conversations":[{"id":"b"}]}"#.utf8))
        XCTAssertEqual(refused.sessions?.map(\.staying), ["working"])
        XCTAssertEqual(refused.conversations?.map(\.staying), [nil])
    }

    func testAReplyFromAnOlderServerHasNoListsRatherThanEmptyOnes() throws {
        let status = try decode(#"{"state":"waiting","busy":1}"#)
        XCTAssertNil(status.agents)
        XCTAssertNil(status.resumes)
        XCTAssertNil(status.agentsTotal)
        XCTAssertNil(status.resumesTotal)
    }

    func testWhatAnAgentCameBackWithoutIsReadAndUnknownCodesAreLeftOut() throws {
        let status = try decode(#"""
        {"state":"none","busy":0,
         "resumes":[{"session":"00112233-4455-6677-8899-aabbccddeeff","state":"back","notKept":["permissionMode","gremlins"]},
                    {"session":"11112233-4455-6677-8899-aabbccddeeff","state":"back"}]}
        """#)
        XCTAssertEqual(status.resumes?.map(\.losses), [[.permissionMode], []])
        XCTAssertEqual(status.resumes?.map(\.state), [.back, .back])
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
