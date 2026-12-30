import AppKit
import ImageIO
@testable import MyTermCore
import UniformTypeIdentifiers
import XCTest

@testable import MyTermUI

@MainActor
final class ConversationImageTests: XCTestCase {
    private var directory = URL(fileURLWithPath: "/")
    private var pasteboard = NSPasteboard.withUniqueName()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "images-\(UUID().uuidString)")
        pasteboard = NSPasteboard.withUniqueName()
    }

    override func tearDown() async throws {
        pasteboard.releaseGlobally()
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    /// Noise, which no format makes small, or one clear colour.
    private func image(_ width: Int, _ height: Int, noise: Bool = false, as type: UTType = .png) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        if noise, let data = context.data {
            arc4random_buf(data, width * height * 4)
            // Opaque, so that the colours stay valid.
            for pixel in 0..<width * height { data.storeBytes(of: 255, toByteOffset: pixel * 4 + 3, as: UInt8.self) }
        }
        let data = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func size(_ data: Data) throws -> CGSize {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return CGSize(width: image.width, height: image.height)
    }

    private func make() async throws -> (ConversationViewModel, ScriptedConversationTransport) {
        let url = URL(filePath: #filePath).deletingLastPathComponent()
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

    // MARK: Copies

    func testASmallImageIsKeptAsItIsInAPrivateFile() async throws {
        let png = try image(40, 20)
        let url = try await ConversationImageFiles(directory: directory).save(.data(png))
        XCTAssertEqual(try Data(contentsOf: url), png)
        XCTAssertEqual(url.pathExtension, "png")
        let file = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(file[.posixPermissions] as? Int, 0o600)
        let folder = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual(folder[.posixPermissions] as? Int, 0o700)
    }

    func testAnImageTooLargeOrInAnotherFormatIsConverted() throws {
        let (wide, wideType) = try ConversationImageFiles.normalized(image(4_000, 1_000))
        XCTAssertEqual(try size(wide), CGSize(width: 2_000, height: 500))
        XCTAssertEqual(wideType, .png)
        let (_, tiffType) = try ConversationImageFiles.normalized(image(40, 20, as: .tiff))
        XCTAssertEqual(tiffType, .png)
        let (noisy, noisyType) = try ConversationImageFiles.normalized(image(1_600, 1_200, noise: true))
        XCTAssertEqual(noisyType, .jpeg)
        XCTAssertLessThanOrEqual(noisy.count, ConversationImageFiles.sizeLimit)
        XCTAssertThrowsError(try ConversationImageFiles.normalized(Data("not an image".utf8)))
    }

    func testOnlyOldCopiesArePruned() async throws {
        let files = ConversationImageFiles(directory: directory)
        files.prune()
        let old = try await files.save(.data(image(4, 4)))
        let new = try await files.save(.data(image(4, 4)))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -31 * 24 * 60 * 60)], ofItemAtPath: old.path)
        files.prune()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.path))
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

    func testAPasteOfImageFilesOrImageDataIsAnImage() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let png = try image(4, 4)
        let picture = directory.appending(path: "a.png")
        let notes = directory.appending(path: "b.txt")
        try png.write(to: picture)
        try Data("b".utf8).write(to: notes)

        func pasted(_ write: (NSPasteboard) -> Void) -> [ConversationImageFiles.Source] {
            pasteboard.clearContents()
            write(pasteboard)
            return ConversationImagePaste.images(on: pasteboard)
        }
        XCTAssertEqual(pasted { $0.writeObjects([picture as NSURL]) }.count, 1)
        XCTAssertEqual(pasted { $0.writeObjects([picture as NSURL, notes as NSURL]) }, [])
        XCTAssertEqual(pasted { $0.setData(png, forType: .png) }, [.data(png)])
        XCTAssertEqual(pasted { $0.setString("words", forType: .string) }, [])
        XCTAssertEqual(pasted {
            $0.setString("words", forType: .string)
            $0.setData(png, forType: .png)
        }, [], "a picture of copied text is not what was copied")
        XCTAssertEqual(pasted {
            $0.setString("https://example.com/a.png", forType: .string)
            $0.setString("https://example.com/a.png", forType: .URL)
            $0.setData(png, forType: .png)
        }, [.data(png)])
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
