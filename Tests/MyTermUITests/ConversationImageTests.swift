import AppKit
import ImageIO
@testable import MyTermCore
import UniformTypeIdentifiers
import XCTest
@testable import MyTermUI

/// What `ConversationImageTests` and `ConversationImageOfflineTests` share.
@MainActor
class ConversationImageTestCase: XCTestCase {
    var directory = URL(fileURLWithPath: "/")
    var pasteboard = NSPasteboard.withUniqueName()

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
    func image(_ width: Int, _ height: Int, noise: Bool = false, as type: UTType = .png) throws -> Data {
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

    func size(_ data: Data) throws -> CGSize {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return CGSize(width: image.width, height: image.height)
    }
}

@MainActor
final class ConversationImageTests: ConversationImageTestCase {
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
}
