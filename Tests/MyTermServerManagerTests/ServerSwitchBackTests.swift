import Foundation
import SQLite3
import XCTest
@testable import MyTermUpdating

final class ServerSwitchBackTests: XCTestCase {
    private var restore: URL!
    private var older: URL!

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        restore = root.appendingPathComponent("restore")
        older = root.appendingPathComponent("older.app")
        try FileManager.default.createDirectory(at: restore, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: older.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try write(info: ["CFBundleShortVersionString": "1.9.38"])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
    }

    func testSplitTerminalsHoldBackAnOlderRelease() throws {
        try save(sessions: 2, place: 0)
        try save(sessions: 3, place: 1)
        try saveOwners(current: 1)
        XCTAssertEqual(refusal(), "2 terminals are still on the previous server. They move by themselves "
            + "when they finish, or you can close them. Then switch back.")
        try save(sessions: 1, place: 0)
        XCTAssertEqual(refusal(), "1 terminal is still on the previous server. It moves by itself when it "
            + "finishes, or you can close it. Then switch back.")
        try FileManager.default.removeItem(at: restore.appendingPathComponent("owners.json"))
        XCTAssertTrue(try XCTUnwrap(refusal()).hasPrefix("Some terminals"))
    }

    func testOneOwnerInTheFirstPlaceLetsAnOlderReleaseBack() throws {
        XCTAssertNil(refusal(), "nothing is saved")
        try save(sessions: 4, place: 0)
        try save(sessions: 0, place: 1)
        try saveOwners(current: 0)
        XCTAssertNil(refusal())
    }

    func testTerminalsOnlyInANumberedPlaceOrOnTheMoveWait() throws {
        try save(sessions: 2, place: 3)
        XCTAssertEqual(refusal(), "The previous server is still finishing up. Try again shortly.")
        try save(sessions: 0, place: 3)
        try saveOwners(current: 0, moves: 1)
        XCTAssertEqual(refusal(), "A terminal is moving between servers. Try again shortly.")
    }

    func testGoingForwardOrToAReleaseThatSeesEveryOwnerNeverWaits() throws {
        try Data("unreadable".utf8).write(to: restore.appendingPathComponent("owners.json"))
        XCTAssertNil(refusal(from: "1.9.38", to: "1.9.41"))
        try write(info: [ServerSwitchBack.severalOwnersKey: true])
        XCTAssertNil(refusal())
    }

    func testAnUnreadableRecordOrAnUnknownTargetWaits() throws {
        try Data(#"{"version":2,"sessions":[]}"#.utf8)
            .write(to: ServerSwitchBack.savedSessions(in: restore, place: 0))
        XCTAssertTrue(try XCTUnwrap(refusal()).contains("couldn’t check"))
        try save(sessions: 1, place: 0)
        try save(sessions: 1, place: 1)
        XCTAssertNotNil(ServerSwitchBack.refusal(currentVersion: "1.9.41", targetVersion: "1.8", target: nil,
                                                 restoreDirectory: restore))
    }

    func testConversationsAnOlderReleaseCannotSeeAreAskedAbout() throws {
        let second = try log("conversations-2.sqlite")
        XCTAssertTrue(try XCTUnwrap(refusal()).contains("couldn’t check"), "a log without its tables tells nothing")
        try second.tables(["moves(conversation TEXT)", "resumes(conversation TEXT, due_ms INTEGER)"])
        XCTAssertNil(refusal())
        try second.add("b", state: #"{"kind":"waiting","waitingFor":"message"}"#)
        XCTAssertEqual(verdict(), .confirm(hidden: 1, message: "1 conversation can’t be used in 1.9.38. "
            + "It stays on this Mac and comes back when you update again."))
        try second.add("c", state: #"{"kind":"idle"}"#)
        XCTAssertEqual(verdict(), .confirm(hidden: 2, message: "2 conversations can’t be used in 1.9.38. "
            + "They stay on this Mac and come back when you update again."))
        XCTAssertNil(refusal(accepted: 2))
        XCTAssertNotNil(refusal(accepted: 1), "one more since the question asks again")
        XCTAssertNil(refusal(from: "1.9.38", to: "1.9.41"), "going forward never waits")
    }

    func testAConversationThatIsNotFinishedCannotBeConfirmedPast() throws {
        let second = try log("conversations-2.sqlite")
        try second.tables(["moves(conversation TEXT)", "resumes(conversation TEXT, due_ms INTEGER)"])
        let waiting = "1 conversation is still working. Switch back when it finishes."
        try second.add("asking", state: #"{"kind":"waiting","waitingFor":"permission"}"#)
        XCTAssertEqual(verdict(), .wait(waiting))
        XCTAssertEqual(refusal(accepted: 10), waiting)
        try second.run("DELETE FROM conversations")
        try second.add("queued", state: #"{"kind":"idle"}"#)
        try second.run(#"INSERT INTO messages VALUES ('queued', '"queued"')"#)
        XCTAssertEqual(verdict(), .wait(waiting))
        try second.run("DELETE FROM messages")
        // One an earlier host still has, whose log has fewer tables.
        let first = try log("conversations.sqlite")
        try first.tables([])
        try first.add("busy", state: #"{"kind":"working"}"#)
        XCTAssertEqual(verdict(), .wait(waiting))
        try first.run("DELETE FROM conversations")
        try second.run("INSERT INTO moves VALUES ('queued')")
        XCTAssertEqual(verdict(), .wait(waiting))
    }

    func testAnIdleConversationWithWorkInTheBackgroundIsStillWorking() throws {
        let second = try log("conversations-2.sqlite")
        try second.tables(["moves(conversation TEXT)"])
        try second.add("a", state: #"{"kind":"idle","background":[{"id":"1","kind":"command","title":"tests"}]}"#)
        XCTAssertEqual(verdict(), .wait("1 conversation is still working. Switch back when it finishes."))
    }

    /// The app can be behind its server, so a newer app is not always a newer server.
    func testAReleaseOlderThanTheSelectedServerIsGoingBack() throws {
        try save(sessions: 1, place: 0)
        try save(sessions: 1, place: 1)
        try select("1.9.42")
        XCTAssertNotNil(refusal(from: "1.9.38", to: "1.9.41"))
        XCTAssertNil(refusal(from: "1.9.38", to: "1.9.42"), "the app catches up with its server")
        XCTAssertNil(refusal(from: "1.9.38", to: "1.9.43"))
    }

    private func select(_ version: String) throws {
        let folder = restore.deletingLastPathComponent().appendingPathComponent("server-activation")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"executable":"file:///tmp/server","manifest":{"version":"\#(version)"}}"#.utf8)
            .write(to: folder.appendingPathComponent("selected.json"))
    }

    private final class TestLog {
        private var database: OpaquePointer?

        init(_ file: URL) throws {
            XCTAssertEqual(sqlite3_open(file.path, &database), SQLITE_OK)
            try run("PRAGMA journal_mode=WAL")
        }

        deinit { sqlite3_close(database) }

        func run(_ statement: String) throws {
            XCTAssertEqual(sqlite3_exec(database, statement, nil, nil, nil), SQLITE_OK, statement)
        }

        func tables(_ more: [String]) throws {
            for table in ["conversations(id TEXT, summary TEXT)", "messages(conversation TEXT, delivery TEXT)"] + more {
                try run("CREATE TABLE \(table)")
            }
        }

        /// Left in the write-ahead log, as it is while the server runs.
        func add(_ id: String, state: String) throws {
            try run("INSERT INTO conversations VALUES ('\(id)', '{\"archived\":false,\"state\":\(state)}')")
        }
    }

    private func log(_ name: String) throws -> TestLog {
        let folder = restore.appendingPathComponent("conversations")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try TestLog(folder.appendingPathComponent(name))
    }

    private func verdict() -> ServerSwitchBack.Verdict {
        ServerSwitchBack.verdict(currentVersion: "1.9.41", targetVersion: "1.9.38", target: older,
                                 restoreDirectory: restore)
    }

    private func refusal(from: String = "1.9.41", to: String = "1.9.38", accepted: Int? = nil) -> String? {
        ServerSwitchBack.refusal(currentVersion: from, targetVersion: to, target: older, restoreDirectory: restore,
                                 accepted: accepted)
    }

    private func write(info: [String: Any]) throws {
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: older.appendingPathComponent("Contents/Info.plist"))
    }

    private func save(sessions: Int, place: Int) throws {
        try JSONSerialization.data(withJSONObject: ["version": 1, "next_generation": 1,
            "sessions": Array(repeating: [String: String](), count: sessions)])
            .write(to: ServerSwitchBack.savedSessions(in: restore, place: place))
    }

    private func saveOwners(current: Int, moves: Int = 0) throws {
        try JSONSerialization.data(withJSONObject: ["version": 1, "owners": [["number": current]],
            "moves": Array(repeating: [String: String](), count: moves)])
            .write(to: restore.appendingPathComponent("owners.json"))
    }
}
