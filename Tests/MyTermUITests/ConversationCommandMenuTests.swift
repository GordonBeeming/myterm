import XCTest
@testable import MyTermCore
@testable import MyTermUI

/// What `ConversationCommandMenuTests` and `ConversationCommandMenuOfflineTests` share.
@MainActor
class ConversationCommandMenuTestCase: XCTestCase {
    func fixture() throws -> [ConversationSequencedEvent] {
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../Fixtures/Conversation/basic-events.jsonl").standardizedFileURL
        let decoder = JSONDecoder()
        return try Data(contentsOf: url).split(separator: UInt8(ascii: "\n")).map {
            try decoder.decode(ConversationSequencedEvent.self, from: Data($0))
        }
    }

    /// Types into the composer and does what the view does when the list is wanted.
    func type(_ text: String, into model: ConversationViewModel) async {
        model.draft = text
        if model.wantedCatalogue != nil { await model.loadCatalogue() }
    }
}

@MainActor
final class ConversationCommandMenuTests: ConversationCommandMenuTestCase {
    func testADraftsListIsAskedForUnderItsProfile() async throws {
        let transport = ScriptedConversationTransport(events: try fixture())
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            baseFolder: "/tmp/projects", picks: ConversationPicks(profile: "work"), openURL: { _, _ in },
            pickFolderElsewhere: { nil })
        await model.activate()
        await type("/", into: model)
        let frame = await transport.requests(of: .catalogue).last
        let request = try JSONDecoder().decode(
            ConversationRequest.Catalogue.self, from: try XCTUnwrap(frame).payload)
        XCTAssertEqual(request.profile, model.currentProfile)
    }
}
