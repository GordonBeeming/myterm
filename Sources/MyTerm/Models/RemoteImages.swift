import Foundation
import MyTermRemote
import MyTermUI

extension ConversationImageFiles {
    /// Attachments of a conversation on another server: sent there, and copied here to be shown.
    static func on(_ client: AccountServerClient, cache: URL) -> ConversationImageFiles {
        let upload: Upload = { data, conversation, progress in
            try await client.uploadImage(data, conversation: conversation,
                                         progress: AccountFileContents.fraction(progress))
        }
        let uploadFile: UploadFile = { file, name, conversation, progress in
            try await client.uploadFile(file, name: name, conversation: conversation,
                                         progress: AccountFileContents.fraction(progress))
        }
        let load: Load = { path in
            try await AccountFileContents.read(limit: AccountServerClient.maximumImageSize,
                                               parts: client.fileContents(path: path))
        }
        return ConversationImageFiles(cache: cache, upload: upload, uploadFile: uploadFile, load: load)
    }
}

/// Puts a server's file back together from the pieces it hands out.
enum AccountFileContents {
    enum Problem: LocalizedError {
        case tooLarge
        case cutShort

        var errorDescription: String? {
            switch self {
            case .tooLarge: "That file is too large to show."
            case .cutShort: "That file changed while it was being read. Try again."
            }
        }
    }

    /// The server reports bytes, and the composer draws a fraction.
    static func fraction(_ report: @escaping @Sendable (Double) -> Void) -> AccountServerClient.UploadProgress {
        { sent, total in report(total > 0 ? Double(sent) / Double(total) : 0) }
    }

    static func read(limit: Int, parts: AsyncThrowingStream<AccountFileChunk, Error>) async throws -> Data {
        var data = Data()
        var size: Int64?
        for try await next in parts {
            guard next.size <= Int64(limit) else { throw Problem.tooLarge }
            guard next.offset == Int64(data.count), size == nil || size == next.size else { throw Problem.cutShort }
            size = next.size
            data.append(next.data)
        }
        // A cancelled stream ends early without saying so.
        try Task.checkCancellation()
        guard Int64(data.count) == size else { throw Problem.cutShort }
        return data
    }
}
