import Foundation
import ImageIO
import OSLog
import UniformTypeIdentifiers

/// Where the images pasted into messages are kept, as files the agent can read. Every image is
/// copied, because a screenshot tool deletes its own file long before a conversation is over.
public struct ConversationImageFiles: Sendable {
    public enum Source: Hashable, Sendable {
        case file(URL)
        case data(Data)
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

    static let retention: TimeInterval = 30 * 24 * 60 * 60
    /// Agents shrink anything larger before looking at it.
    static let longestEdge = 2_000
    /// Ten of these stay inside what the server takes with one message.
    static let sizeLimit = 800_000
    /// Read into memory whole, so anything no screenshot or photo comes near is turned away.
    static let sourceLimit = 100_000_000

    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// Copies the image, made small enough to send and in a format every agent takes.
    func save(_ source: Source) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let data = switch source {
            case .file(let url): try Self.contents(of: url)
            case .data(let data): data
            }
            guard data.count <= Self.sourceLimit else { throw Problem.tooLarge }
            let (bytes, type) = try Self.normalized(data)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let url = directory.appending(
                path: "\(UUID().uuidString).\(type.preferredFilenameExtension ?? "png")", directoryHint: .notDirectory)
            guard FileManager.default.createFile(
                atPath: url.path, contents: bytes, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            return url
        }.value
    }

    private static func contents(of url: URL) throws -> Data {
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > sourceLimit {
            throw Problem.tooLarge
        }
        return try Data(contentsOf: url)
    }

    /// Removes copies old enough that their conversation has moved on.
    public func prune(now: Date = Date()) {
        do {
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            let files = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])
            for file in files {
                let values = try file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values.isRegularFile == true, let modified = values.contentModificationDate,
                      now.timeIntervalSince(modified) > Self.retention else { continue }
                try FileManager.default.removeItem(at: file)
            }
        } catch {
            Logger(subsystem: "com.gordonbeeming.myterm", category: "conversation-images")
                .error("Could not prune old conversation images: \(error.localizedDescription, privacy: .public)")
        }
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
        for edge in [longestEdge, 1_400, 1_000] {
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
