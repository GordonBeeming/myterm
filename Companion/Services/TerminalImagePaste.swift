import Foundation
import ImageIO
import MyTermCore
import MyTermRemote
import UIKit

/// Converts a selected photo into a format a server's terminal can take.
enum CompanionImagePreparation {
    static func prepareForUpload(_ data: Data) async throws -> (data: Data, contentType: RemoteTerminalImageType) {
        try Task.checkCancellation()
        let worker = Task.detached { try prepare(data) }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            worker.cancel()
        }
    }

    static func prepare(_ data: Data) throws -> (data: Data, contentType: RemoteTerminalImageType) {
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= 32 * 1_024 * 1_024 else {
            throw RemoteError.messageTooLarge
        }
        if data.count <= RemoteImageChunkPayload.maximumTotalBytes,
           data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) {
            return (data, .png)
        } else if data.count <= RemoteImageChunkPayload.maximumTotalBytes,
                  data.starts(with: [0xff, 0xd8, 0xff]) {
            return (data, .jpeg)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw unreadableImage()
        }
        for maximumPixels in [4096, 3072, 2048, 1024] {
            try Task.checkCancellation()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixels
            ] as CFDictionary) else { throw unreadableImage() }
            let photo = UIImage(cgImage: image)
            switch image.alphaInfo {
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                // PNG retains transparency instead of letting JPEG turn clear pixels black.
                if let png = photo.pngData(), png.count <= RemoteImageChunkPayload.maximumTotalBytes {
                    return (png, .png)
                }
            default:
                for quality in [0.9, 0.7, 0.5] {
                    try Task.checkCancellation()
                    if let jpeg = photo.jpegData(compressionQuality: quality),
                       jpeg.count <= RemoteImageChunkPayload.maximumTotalBytes {
                        return (jpeg, .jpeg)
                    }
                }
            }
        }
        throw unreadableImage()
    }

    private static func unreadableImage() -> NSError {
        NSError(domain: "MyTermImagePaste", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "This image could not be prepared for upload. Choose another photo."])
    }
}

/// The path of a pasted image, as typed into the terminal.
enum TerminalImagePath {
    private static let plain = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-")

    /// Backslash-escaped, the way a file dragged into a terminal arrives, which agents recognise
    /// as a file. A path holding control characters would type them into the shell, so it is refused.
    static func typed(_ path: String) throws -> String {
        guard path.hasPrefix("/"),
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw RemoteError.invalidMessage }
        return path.map { plain.contains($0) || !$0.isASCII ? String($0) : "\\\($0)" }.joined()
    }
}

extension SceneModel {
    /// Puts an image on the terminal's server and types its path there. No Return is sent.
    func pasteImage(_ data: Data, route: TerminalRoute) async throws {
        guard terminalStates[route.id]?.ownsControl == true else { throw TerminalComposerError.requiresControl }
        let prepared = try await CompanionImagePreparation.prepareForUpload(data)
        let path: String
        if let imageUploader {
            path = try await imageUploader(prepared.data, route)
        } else {
            guard let client = account?.client(for: route.serverID) else { throw AccountModelError.unknownServer }
            path = try await client.uploadImage(prepared.data, session: route.sessionID)
        }
        try Task.checkCancellation()
        // The upload takes a while, and control can move to another device meanwhile.
        try await insertComposedText(try TerminalImagePath.typed(path) + " ", appendReturn: false, route: route)
    }
}
