import ImageIO
import MyTermCore
@testable import MyTermUI
import UniformTypeIdentifiers
import XCTest
import os

/// Stands for the server the files are uploaded to.
private final class UploadServer: Sendable {
    struct State {
        var images: [String: Data] = [:]
        var files: [String] = []
        /// How many of the next uploads lose the connection.
        var drops = 0
        var attempts = 0
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    private func accept(_ store: @Sendable (inout State, Int) -> String) throws -> String {
        try state.withLock { state in
            state.attempts += 1
            if state.drops > 0 {
                state.drops -= 1
                throw URLError(.networkConnectionLost)
            }
            return store(&state, state.attempts)
        }
    }

    func files(cache: URL) -> ConversationImageFiles {
        ConversationImageFiles(
            cache: cache,
            upload: { data, _, _ in
                try self.accept { state, number in
                    let path = "/uploads/\(number).jpg"
                    state.images[path] = data
                    return path
                }
            },
            uploadFile: { _, name, _, _ in
                try self.accept { state, number in
                    state.files.append(name)
                    return "/uploads/\(number)/\(name)"
                }
            },
            load: { path in
                try self.state.withLock { state in
                    guard let data = state.images[path] else { throw URLError(.fileDoesNotExist) }
                    return data
                }
            })
    }
}

@MainActor
final class ConversationAttachmentOfflineTests: XCTestCase {
    private var directory = URL(fileURLWithPath: "/")
    private let server = UploadServer()

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "attachments-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testFourImagesAndAFileGoInOneMessage() async throws {
        let (model, transport) = try await makeModel()
        model.draft = "compare " + (try XCTUnwrap(model.attach(try pictures(4) + [notes()])))
        try await eventually { model.canSend }
        XCTAssertEqual(model.heldAttachments.map(\.name), ["Image 1", "Image 2", "Image 3", "Image 4", "File 1"])

        await model.send()

        let sent = try await lastSend(transport)
        XCTAssertEqual(images(sent).map(\.name), ["Image 1", "Image 2", "Image 3", "Image 4"])
        XCTAssertTrue(images(sent).allSatisfy { $0.path.hasPrefix("/uploads/") })
        XCTAssertTrue(sent.text.hasPrefix("compare [Image 1] "))
        XCTAssertTrue(sent.text.contains("\n\n[File 1] is /uploads/"), sent.text)
        XCTAssertTrue(sent.text.hasSuffix("/notes.txt"), sent.text)
        XCTAssertEqual(server.state.withLock { $0.files }, ["notes.txt"])
    }

    func testOneFailedUploadIsRetriedWithoutLosingTheRest() async throws {
        let (model, transport) = try await makeModel()
        server.state.withLock { $0.drops = 1 }
        model.draft = try XCTUnwrap(model.attach(try pictures(4) + [notes()])) + "look"
        try await eventually { model.heldAttachments.filter { $0.path != nil }.count == 4 }
        try await eventually { model.heldAttachments.contains { $0.failure != nil } }
        let written = model.draft
        let uploaded = Set(model.heldAttachments.compactMap(\.path))
        XCTAssertFalse(model.canSend, "one is not on the server")

        model.retryAttachment(try XCTUnwrap(model.heldAttachments.first { $0.failure != nil }).id)
        try await eventually { model.canSend }

        XCTAssertEqual(model.draft, written)
        XCTAssertTrue(uploaded.isSubset(of: Set(model.heldAttachments.compactMap(\.path))))
        XCTAssertEqual(server.state.withLock { $0.attempts }, 6, "only the failed one went again")
        await model.send()
        let sent = try await lastSend(transport)
        XCTAssertEqual(images(sent).count, 4)
        XCTAssertTrue(sent.text.contains("[File 1] is "))
    }

    func testAnAttachmentRemovedFromTheMiddleLeavesTheOthers() async throws {
        let (model, transport) = try await makeModel()
        model.draft = try XCTUnwrap(model.attach(try pictures(4) + [notes()]))
        try await eventually { model.canSend }

        model.removeImage(try XCTUnwrap(model.heldAttachments.first { $0.name == "Image 2" }))

        XCTAssertEqual(model.draft, "[Image 1] [Image 3] [Image 4] [File 1] ")
        await model.send()
        let sent = try await lastSend(transport)
        XCTAssertEqual(images(sent).map(\.name), ["Image 1", "Image 3", "Image 4"])
    }

    func testTheDraftAndFinishedUploadsSurviveADrop() async throws {
        let (first, _) = try await makeModel()
        first.draft = try XCTUnwrap(first.attach(try pictures(2))) + "look"
        try await eventually { first.canSend }
        server.state.withLock { $0.drops = 2 }
        first.draft += " " + (try XCTUnwrap(first.attach(try pictures(1) + [notes()])))
        try await eventually { first.heldAttachments.filter { $0.failure != nil }.count == 2 }
        let text = first.draft
        let held = first.heldAttachments

        // The pane state is rebuilt, as after the app comes back, and the connection with it.
        let (second, transport) = try await makeModel()
        second.draft = text
        second.restoreAttachments(held)
        try await eventually { second.canSend }

        XCTAssertEqual(server.state.withLock { $0.attempts }, 6, "the two that had arrived did not go again")
        await second.send()
        let sent = try await lastSend(transport)
        XCTAssertEqual(images(sent).count, 3)
        XCTAssertTrue(sent.text.contains("[File 1] is "))
    }

    func testAServerWithoutUploadedImagesGetsTheirPathsInTheText() async throws {
        let (model, transport) = try await makeModel(features: [ConversationFeature.images])
        model.draft = "see " + (try XCTUnwrap(model.attach(try pictures(2))))
        try await eventually { model.canSend }

        await model.send()

        let sent = try await lastSend(transport)
        XCTAssertEqual(images(sent), [])
        XCTAssertTrue(sent.text.contains("[Image 1] is /uploads/"), sent.text)
        XCTAssertTrue(sent.text.contains("[Image 2] is /uploads/"), sent.text)
        XCTAssertNil(model.actionError)

        // What the transcript shows again from that text.
        let shown = ConversationFileLines.split(sent.text)
        XCTAssertEqual(shown.images.map(\.name), ["Image 1", "Image 2"])
        XCTAssertEqual(shown.text, "see [Image 1] [Image 2] ")
    }

    func testTenPhotosFitInOneMessage() async throws {
        let (model, transport) = try await makeModel()
        let photo = try photo(width: 4_000, height: 3_000)
        model.draft = try XCTUnwrap(model.attach(Array(repeating: .data(photo), count: 10)))
        try await eventually(timeout: 120) { model.canSend }

        await model.send()

        XCTAssertNil(model.actionError)
        let sent = try await lastSend(transport)
        XCTAssertEqual(images(sent).count, 10)
        let uploaded = server.state.withLock { $0.images }
        let total = images(sent).compactMap { uploaded[$0.path]?.count }.reduce(0, +)
        XCTAssertEqual(uploaded.count, 10)
        XCTAssertLessThanOrEqual(total, 8 * 1024 * 1024)
        for data in uploaded.values {
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertLessThanOrEqual(max(image.width, image.height), 2_000)
        }
    }

    private func makeModel(
        features: [String] = [ConversationFeature.images, "uploadedImages"]
    ) async throws -> (ConversationViewModel, ScriptedConversationTransport) {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "basic-events", withExtension: "jsonl"))
        let transport = try ScriptedConversationTransport(jsonl: Data(contentsOf: url))
        await transport.setFeatures(features)
        let session = ConversationSession(transport: transport, client: .init(name: "Test phone", kind: .iphone))
        let model = ConversationViewModel(
            session: session, conversationID: "conv-1", baseFolder: "/tmp", serverName: "Studio",
            openURL: { _, _ in }, pickFolderElsewhere: { nil })
        model.imageFiles = server.files(cache: directory.appending(path: "cache"))
        await model.activate()
        try await eventually { model.isLive }
        return (model, transport)
    }

    private func lastSend(_ transport: ScriptedConversationTransport) async throws -> ConversationRequest.Send {
        let sends = await transport.requests(of: .send)
        return try JSONDecoder().decode(ConversationRequest.Send.self, from: XCTUnwrap(sends.last).payload)
    }

    private func images(_ sent: ConversationRequest.Send) -> [ConversationImage] {
        sent.images ?? []
    }

    private func notes() throws -> ConversationImageFiles.Source {
        let url = directory.appending(path: "notes.txt")
        try Data("notes".utf8).write(to: url)
        return .document(url)
    }

    private func pictures(_ count: Int) throws -> [ConversationImageFiles.Source] {
        Array(repeating: .data(try photo(width: 40, height: 30)), count: count)
    }

    /// Noise, which no format makes small, as a JPEG like a camera's.
    private func photo(width: Int, height: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let pixels = try XCTUnwrap(context.data)
        arc4random_buf(pixels, width * height * 4)
        let data = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                                   [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func eventually(timeout: TimeInterval = 10, _ condition: () -> Bool,
                            file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out", file: file, line: line)
    }
}
