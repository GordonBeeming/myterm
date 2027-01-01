import Foundation
import os

/// Something being sent to a server, read a piece at a time.
struct AccountUpload: Sendable {
    let kind: String
    let name: String?
    let session: UUID?
    let conversation: String?
    let size: Int
    /// Up to `count` bytes from `offset`.
    let read: @Sendable (_ offset: Int, _ count: Int) throws -> Data
}

/// A file held open for as long as it is being sent, so that replacing it cannot mix two files.
final class AccountFile: Sendable {
    private let handle: OSAllocatedUnfairLock<FileHandle>

    init(_ url: URL) throws {
        handle = OSAllocatedUnfairLock(uncheckedState: try FileHandle(forReadingFrom: url))
    }

    func size() throws -> Int {
        try handle.withLock { Int(try $0.seekToEnd()) }
    }

    func read(at offset: Int, count: Int) throws -> Data {
        try handle.withLock { handle in
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: count) ?? Data()
        }
    }

    deinit {
        do { try handle.withLock { try $0.close() } } catch {
            // Only ever read from, so there is nothing that closing could have failed to save.
        }
    }
}
