import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Where the attachments of messages are kept, as files the agent can read. Every one is copied,
/// because a screenshot tool deletes its own file long before a conversation is over.
/// None is removed by age: which of them a conversation or draft still names cannot be told from here,
/// and one that is named has to stay readable for as long as it is.
public struct ConversationImageFiles: Sendable {
    public enum Source: Hashable, Sendable {
        /// An image file.
        case file(URL)
        /// An image held in memory.
        case data(Data)
        /// Any other file, sent as it is.
        case document(URL)
    }

    public enum Problem: LocalizedError {
        case notAnImage
        case tooLarge

        public var errorDescription: String? {
            switch self {
            case .notAnImage: "That image could not be read."
            case .tooLarge: "It is larger than \(ConversationImageFiles.sourceLimit / 1_000_000) MB."
            }
        }
    }

    /// Agents shrink anything larger before looking at it.
    static let longestEdge = 2_000
    /// Ten of these stay inside what the server takes with one message.
    static let sizeLimit = 800_000
    /// Read into memory whole, so anything no screenshot or photo comes near is turned away.
    static let sourceLimit = 100_000_000

    /// How much of an upload the server has taken, from 0 to 1.
    public typealias Progress = @Sendable (Double) -> Void
    /// Puts an image on the server a conversation runs on and returns its path there.
    public typealias Upload = @Sendable (_ data: Data, _ conversation: String?, _ progress: @escaping Progress)
        async throws -> String
    /// The same for any other file.
    public typealias UploadFile = @Sendable (_ file: URL, _ name: String, _ conversation: String?,
                                             _ progress: @escaping Progress) async throws -> String
    /// Reads an image back from that server, for one this device holds no copy of.
    public typealias Load = @Sendable (String) async throws -> Data

    private let directory: URL
    private let upload: Upload?
    private let uploadFile: UploadFile?
    private let load: Load?

    /// For a conversation on this computer: the agent reads the copies kept in `directory`.
    public init(directory: URL) {
        self.directory = directory
        upload = nil
        uploadFile = nil
        load = nil
    }

    /// For a conversation on another server. `directory` only holds this device's copies, so that
    /// thumbnails do not fetch what was just sent.
    public init(cache directory: URL, upload: @escaping Upload, uploadFile: @escaping UploadFile,
                load: @escaping Load) {
        self.directory = directory
        self.upload = upload
        self.uploadFile = uploadFile
        self.load = load
    }

    /// Whether a failed attachment is worth keeping to try again.
    var sendsElsewhere: Bool { upload != nil }

    /// Copies the image, made small enough to send and in a format every agent takes. The result
    /// names the file where the agent will read it.
    func save(_ source: Source, conversation: String? = nil,
              progress: @escaping Progress = { _ in }) async throws -> URL {
        if case .document(let file) = source {
            return try await saveDocument(file, conversation: conversation, progress: progress)
        }
        let (url, bytes) = try await write(source)
        guard let upload else { return url }
        let path: String
        do { path = try await upload(bytes, conversation, progress) }
        catch {
            // The source is still held, so a retry writes the copy again.
            try FileManager.default.removeItem(at: url)
            throw error
        }
        let copy = cached(path)
        if !FileManager.default.fileExists(atPath: copy.path) {
            try FileManager.default.moveItem(at: url, to: copy)
        }
        return URL(fileURLWithPath: path)
    }

    /// Takes a copy of a file picked or dropped, which may only be readable now.
    func stage(_ file: URL) throws -> URL {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let folder = directory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let copy = folder.appending(path: file.lastPathComponent, directoryHint: .notDirectory)
        try FileManager.default.copyItem(at: file, to: copy)
        return copy
    }

    private func saveDocument(_ file: URL, conversation: String?,
                              progress: @escaping Progress) async throws -> URL {
        guard let uploadFile else { return file }
        return URL(fileURLWithPath: try await uploadFile(file, file.lastPathComponent, conversation, progress))
    }

    /// The file on this device that shows the image a message names by `path`.
    func localFile(for path: String) async throws -> URL {
        guard let load else { return URL(fileURLWithPath: path) }
        let copy = cached(path)
        if FileManager.default.fileExists(atPath: copy.path) { return copy }
        let data = try await load(path)
        try createDirectory()
        try data.write(to: copy, options: .atomic)
        return copy
    }

    private func cached(_ path: String) -> URL {
        let name = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: "\(name).\((path as NSString).pathExtension)", directoryHint: .notDirectory)
    }

    private func createDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    private func write(_ source: Source) async throws -> (URL, Data) {
        try await Task.detached(priority: .userInitiated) {
            let data = switch source {
            case .file(let url), .document(let url): try Self.contents(of: url)
            case .data(let data): data
            }
            guard data.count <= Self.sourceLimit else { throw Problem.tooLarge }
            let (bytes, type) = try Self.normalized(data)
            try createDirectory()
            let url = directory.appending(
                path: "\(UUID().uuidString).\(type.preferredFilenameExtension ?? "png")", directoryHint: .notDirectory)
            guard FileManager.default.createFile(
                atPath: url.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return (url, bytes)
        }.value
    }

    private static func contents(of url: URL) throws -> Data {
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > sourceLimit {
            throw Problem.tooLarge
        }
        return try Data(contentsOf: url)
    }

    static func normalized(_ data: Data) throws -> (Data, UTType) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { throw Problem.notAnImage }
        let isUpright = (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1
        if [.png, .jpeg, .gif, .webP].contains(type), isUpright, max(width, height) <= longestEdge,
           data.count <= sizeLimit {
            return (data, type)
        }
        for edge in [longestEdge, 1_400, 1_000, 700, 500] {
            guard let image = thumbnail(of: source, edge: min(edge, max(width, height))) else {
                throw Problem.notAnImage
            }
            if edge == longestEdge, let png = encode(image, as: .png), png.count <= sizeLimit { return (png, .png) }
            guard let opaque = onWhite(image) else { throw Problem.notAnImage }
            for quality in [0.85, 0.6, 0.4] {
                if let jpeg = encode(opaque, as: .jpeg, quality: quality), jpeg.count <= sizeLimit {
                    return (jpeg, .jpeg)
                }
            }
        }
        throw Problem.notAnImage
    }

    static func thumbnail(of source: CGImageSource, edge: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
        ] as CFDictionary)
    }

    /// JPEG has no transparency, and what was clear would come out black.
    private static func onWhite(_ image: CGImage) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(bounds)
        context.draw(image, in: bounds)
        return context.makeImage()
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double = 1) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
