import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI
import XCTest
import os
@testable import MyTermCompanion

@MainActor
final class ConversationTests: XCTestCase {
    func testNewConversationIsOfferedUntilSomeoneTurnsItOff() throws {
        let suite = "conversation-setting-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Read the way the screens read it.
        func offered() -> Bool {
            AppStorage(wrappedValue: CompanionConversationServer.settingDefault,
                       CompanionConversationServer.settingKey, store: defaults).wrappedValue
        }

        XCTAssertTrue(offered(), "never chosen")
        defaults.set(false, forKey: CompanionConversationServer.settingKey)
        XCTAssertFalse(offered(), "turned off")
        defaults.set(true, forKey: CompanionConversationServer.settingKey)
        XCTAssertTrue(offered(), "turned on")
    }

    func testWhatATapCanOpenOnThisDevice() throws {
        let cases: [(String, Bool, CompanionConversationServer.Opening)] = [
            ("https://example.com/issues/1", true, .web),
            ("http://localhost:4000/review", false, .serverPage),
            ("file:///tmp/report.html", false, .serverPage),
            ("file:///tmp/REPORT.HTM", false, .serverPage),
            ("file:///tmp/notes.txt", false, .serverFile),
            ("file:///tmp/shot.png", false, .serverFile),
            ("mailto:someone@example.com", true, .unsupported),
        ]
        for (address, isReachable, expected) in cases {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertEqual(CompanionConversationServer.Opening(url, isReachable: isReachable), expected, address)
        }
    }

    func testUnsentTextComesBackWhenTheServerIsSelectedAgain() async throws {
        let drafts = ConversationDrafts()
        let first = CompanionConversationServer(serverID: "kept", name: "Server", drafts: drafts)
        await first.follow(ControlledTransport())
        let new = ConversationRoute.new(serverID: "kept", baseFolder: "/demo")
        let existing = ConversationRoute(serverID: "kept", conversationID: "c1", baseFolder: "/demo")
        try XCTUnwrap(first.model(for: new)).draft = "a new one"
        try XCTUnwrap(first.model(for: existing)).draft = "a reply"
        await first.close()

        let second = CompanionConversationServer(serverID: "kept", name: "Server", drafts: drafts)
        await second.follow(ControlledTransport())
        let resumed = try XCTUnwrap(second.resumedNewConversation())
        XCTAssertEqual(resumed.baseFolder, "/demo")
        XCTAssertEqual(second.model(for: resumed)?.draft, "a new one")
        XCTAssertEqual(second.model(for: existing)?.draft, "a reply")
        await second.close()
    }

    func testAFolderCanBeFilteredOrTypedInFull() async throws {
        let browser = ServerFolderBrowser()
        browser.filter(".config")
        XCTAssertEqual(browser.request.filter, ".config")
        browser.go(to: " /srv/work/ ")
        XCTAssertEqual(browser.path, "/srv/work")
        XCTAssertNil(browser.request.filter)
        browser.go(to: "relative")
        XCTAssertEqual(browser.path, "/srv/work")
        XCTAssertNotNil(browser.problem)
    }

    func testARowSaysIdleForAFinishedTurnAndWaitingForAQuestion() {
        let finished = waitingSummary(id: "c1", waitingFor: .message)
        XCTAssertTrue(CompanionConversationRow.accessibilityLabel(finished).contains("Idle"))
        XCTAssertFalse(CompanionConversationRow.accessibilityLabel(finished).contains("Waiting for you"))

        let asking = waitingSummary(id: "c2", waitingFor: .question)
        XCTAssertTrue(CompanionConversationRow.accessibilityLabel(asking).contains("Waiting for you"))
    }
}
