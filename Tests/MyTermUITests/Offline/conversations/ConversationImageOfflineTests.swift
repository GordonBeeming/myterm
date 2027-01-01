import AppKit
import ImageIO
@testable import MyTermCore
import UniformTypeIdentifiers
import XCTest
@testable import MyTermUI

@MainActor
final class ConversationImageOfflineTests: ConversationImageTestCase {
    private func make() async throws -> (ConversationViewModel, ScriptedConversationTransport) {
        let url = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "../Fixtures/Conversation/basic-events.jsonl").standardizedFileURL
        let transport = try ScriptedConversationTransport(jsonl: Data(contentsOf: url))
        let session = ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac))
        let model = ConversationViewModel(
            session: session, conversationID: "conv-1", baseFolder: "/tmp", serverName: "Studio",
            openURL: { _, _ in }, pickFolderElsewhere: { nil })
        model.imageFiles = ConversationImageFiles(directory: directory)
        await model.activate()
        try await until { model.isLive }
        return (model, transport)
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out", file: file, line: line)
    }

    // MARK: The message being written

    func testAnImageIsSentUnderThePlaceholderInTheText() async throws {
        let (model, transport) = try await make()
        let text = try XCTUnwrap(model.attach([.data(image(8, 8)), .data(image(8, 8))]))
        XCTAssertEqual(text, "[Image 1] [Image 2] ")
        model.draft = "compare " + text
        XCTAssertFalse(model.canSend, "its copy is not written yet")
        try await until { model.canSend }
        XCTAssertEqual(model.draftImages.map(\.name), ["Image 1", "Image 2"])

        // Deleting the placeholder takes the image out, and undoing that brings it back.
        model.draft = "compare [Image 2]"
        XCTAssertEqual(model.draftImages.map(\.number), [2])
        model.draft = "compare " + text
        XCTAssertEqual(model.draftImages.map(\.number), [1, 2])
        model.removeImage(try XCTUnwrap(model.draftImages.first))
        XCTAssertEqual(model.draft, "compare [Image 2] ")

        let path = try XCTUnwrap(model.draftImages.first?.path)
        await model.send()
        XCTAssertEqual(model.draftImages, [])
        let sends = await transport.requests(of: .send)
        let sent = try JSONDecoder().decode(ConversationRequest.Send.self, from: XCTUnwrap(sends.last).payload)
        XCTAssertEqual(sent.text, "compare [Image 2] ")
        XCTAssertEqual(sent.images, [ConversationImage(name: "Image 2", path: path)])
    }

    func testAnImageThatCannotBeReadIsTakenOutAgain() async throws {
        let (model, _) = try await make()
        model.draft = try "see " + XCTUnwrap(model.attach([.data(Data("nothing".utf8))]))
        try await until { model.actionError != nil }
        XCTAssertEqual(model.draft, "see ")
        XCTAssertEqual(model.draftImages, [])
        XCTAssertTrue(model.canSend)
    }

    func testAMessageTakesTenImages() async throws {
        let (model, _) = try await make()
        let picture = try ConversationImageFiles.Source.data(image(4, 4))
        model.draft = try XCTUnwrap(model.attach(Array(repeating: picture, count: 10)))
        XCTAssertNil(model.attach([picture]))
        XCTAssertNotNil(model.actionError)
        try await until { model.canSend }
    }

    func testARemovedImageStillBeingCopiedDoesNotLandInTheNextOne() async throws {
        let (model, _) = try await make()
        model.draft = try XCTUnwrap(model.attach([.data(image(1_600, 1_200, noise: true))]))
        model.removeImage(try XCTUnwrap(model.draftImages.first))
        let second = try image(4, 4)
        model.draft = try XCTUnwrap(model.attach([.data(second)]))
        XCTAssertEqual(model.draftImages.map(\.name), ["Image 1"])
        try await until { model.canSend }
        // Long enough for the first, slower copy to be written as well.
        try await until { (try? FileManager.default.contentsOfDirectory(atPath: self.directory.path).count) == 2 }
        try await Task.sleep(for: .milliseconds(50))
        let path = try XCTUnwrap(model.draftImages.first?.path)
        XCTAssertEqual(try size(Data(contentsOf: URL(fileURLWithPath: path))), CGSize(width: 4, height: 4))
        XCTAssertNil(model.actionError)
    }

    func testADraftBroughtOverTheLimitSaysSoInsteadOfSending() async throws {
        let (model, transport) = try await make()
        model.draft = try XCTUnwrap(model.attach([.data(image(4, 4))]))
        try await until { model.canSend }
        let images = (1...10).map { ConversationImage(name: "Image \($0)", path: "/\($0)") }
        model.reuse(ConversationMessageEntry(
            id: "m", text: images.map { "[\($0.name)]" }.joined(), images: images, delivery: .undelivered))
        await model.send()
        XCTAssertNotNil(model.actionError)
        XCTAssertEqual(model.draftImages.count, 11)
        let sends = await transport.requests(of: .send)
        XCTAssertTrue(sends.isEmpty)
    }

    func testAMessageBroughtBackKeepsItsImagesApartFromTheNewOnes() async throws {
        let (model, _) = try await make()
        model.draft = try XCTUnwrap(model.attach([.data(image(4, 4))]))
        try await until { model.canSend }
        let new = try XCTUnwrap(model.draftImages.first?.path)
        model.reuse(ConversationMessageEntry(
            id: "m", text: "a [Image 1] b [Image 2]",
            images: [.init(name: "Image 1", path: "/one"), .init(name: "Image 2", path: "/two")],
            delivery: .undelivered))
        XCTAssertEqual(model.draft, "a [Image 3] b [Image 2]\n[Image 1] ")
        XCTAssertEqual(Set(model.sendableImages), [
            .init(name: "Image 1", path: new), .init(name: "Image 2", path: "/two"), .init(name: "Image 3", path: "/one"),
        ])
    }

    // MARK: Pasting

    func testAMessageMovedToAnotherPaneTakesItsImagesEvenOnesStillBeingCopied() async throws {
        let (first, _) = try await make()
        let (second, _) = try await make()
        let (third, _) = try await make()
        first.draft = try XCTUnwrap(first.attach([.data(try image(40, 20))])) + "look"
        let written = first.draft
        XCTAssertNil(first.draftImages.first?.path)

        second.takeDraft(from: first)
        third.takeDraft(from: second)

        XCTAssertEqual(third.draft, written)
        try await until { third.draftImages.first?.path != nil }
        XCTAssertEqual(third.sendableImages.count, 1)
        XCTAssertTrue(first.draft.isEmpty && first.attachedImages.isEmpty)
        XCTAssertTrue(second.draft.isEmpty && second.attachedImages.isEmpty)
    }

    func testAPastedImageReplacesTheSelection() async throws {
        let (model, _) = try await make()
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        field.string = "see this one"
        field.setSelectedRange(NSRange(location: 4, length: 4))
        pasteboard.clearContents()
        pasteboard.setString("words", forType: .string)
        XCTAssertFalse(ConversationImagePaste.paste(from: pasteboard, into: field, model: model))
        pasteboard.clearContents()
        pasteboard.setData(try image(4, 4), forType: .png)
        XCTAssertTrue(ConversationImagePaste.paste(from: pasteboard, into: field, model: model))
        XCTAssertEqual(field.string, "see [Image 1]  one")
        model.imageFiles = nil
        XCTAssertFalse(ConversationImagePaste.paste(from: pasteboard, into: field, model: model))
    }
}
