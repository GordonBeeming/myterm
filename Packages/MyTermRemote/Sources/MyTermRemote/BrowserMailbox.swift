import Foundation

/// A server's latest opaque browser snapshot. `generation` identifies the layout key that sealed it.
public struct BrowserMailboxValue: Sendable, Equatable {
    public let revision: UInt64
    public let data: Data
    public let generation: UInt32

    public init(revision: UInt64, data: Data, generation: UInt32) {
        self.revision = revision
        self.data = data
        self.generation = generation
    }
}

public enum BrowserMailboxError: Error, Equatable, Sendable {
    case expired(revision: UInt64)
}

/// Conditional storage for ciphertext shared by independently verified clients.
public protocol BrowserMailbox: Sendable {
    func browserRead(key: String, generation: UInt32) async throws -> BrowserMailboxValue
    func browserWrite(key: String, expected: UInt64, data: Data, transient: Bool, generation: UInt32) async throws -> Bool
}

extension AccountServerClient: BrowserMailbox {
    private struct ReadReply: Decodable {
        let state: String
        let revision: UInt64?
        let generation: UInt32
        let total: Int
        let offset: Int
        let data: String?
    }
    private struct WriteReply: Decodable { let written: Bool }
    private struct ReadRequest: Encodable { let key: String; let generation: UInt32; let offset: Int }
    private struct WriteRequest: Encodable {
        let action: String
        let id: String
        let key: String
        let expected: UInt64
        let generation: UInt32
        let total: Int
        let offset: Int
        let data: String
        let transient: Bool
    }

    public func browserRead(key: String, generation: UInt32) async throws -> BrowserMailboxValue {
        guard Self.validBrowserMailboxKey(key) else { throw RemoteError.invalidMessage }
        return try await exchange { frames in
            var offset = 0
            var snapshot = Data()
            var first: ReadReply?
            repeat {
                let request = try JSONEncoder().encode(ReadRequest(key: key, generation: generation, offset: offset))
                try await frames.send(AccountWire.Request.browserMailboxRead, request)
                let reply = try AccountWire.decode(ReadReply.self, from: await frames.reply(AccountWire.Reply.browserMailboxRead))
                switch reply.state {
                case "empty":
                    guard first == nil, reply.total == 0 else { throw RemoteError.invalidResponse }
                    return BrowserMailboxValue(revision: 0, data: Data(), generation: reply.generation)
                case "expired":
                    guard let revision = reply.revision else { throw RemoteError.invalidResponse }
                    throw BrowserMailboxError.expired(revision: revision)
                case "present":
                    guard reply.total >= 0, reply.total <= 512 * 1024, reply.offset == offset,
                          reply.revision != nil, let encoded = reply.data,
                          let page = Data(base64URL: encoded), page.count <= 24_000,
                          offset + page.count <= reply.total, !page.isEmpty || offset == reply.total else {
                        throw RemoteError.invalidResponse
                    }
                    if let first {
                        guard reply.revision == first.revision, reply.generation == first.generation,
                              reply.total == first.total else { throw RemoteError.invalidResponse }
                    } else { first = reply }
                    snapshot.append(page)
                    offset += page.count
                default: throw RemoteError.invalidResponse
                }
            }
            while offset < (first?.total ?? 0)
            guard let first, let revision = first.revision, snapshot.count == first.total else { throw RemoteError.invalidResponse }
            return BrowserMailboxValue(revision: revision, data: snapshot, generation: first.generation)
        }
    }

    public func browserWrite(key: String, expected: UInt64, data: Data, transient: Bool, generation: UInt32) async throws -> Bool {
        guard Self.validBrowserMailboxKey(key), data.count <= 512 * 1024 else { throw RemoteError.invalidMessage }
        return try await exchange { frames in
            let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let begin = try JSONEncoder().encode(WriteRequest(action: "begin", id: id, key: key,
                expected: expected, generation: generation, total: data.count, offset: 0, data: "", transient: transient))
            try await frames.send(AccountWire.Request.browserMailboxWrite, begin)
            _ = try AccountWire.decode(WriteReply.self, from: await frames.reply(AccountWire.Reply.browserMailboxWrite))
            for offset in stride(from: 0, to: data.count, by: 24_000) {
                let end = min(offset + 24_000, data.count)
                let chunk = data.subdata(in: offset..<end)
                let request = try JSONEncoder().encode(WriteRequest(action: "chunk", id: id, key: key,
                    expected: expected, generation: generation, total: data.count, offset: offset,
                    data: chunk.base64URL, transient: transient))
                try await frames.send(AccountWire.Request.browserMailboxWrite, request)
                _ = try AccountWire.decode(WriteReply.self, from: await frames.reply(AccountWire.Reply.browserMailboxWrite))
            }
            let commit = try JSONEncoder().encode(WriteRequest(action: "commit", id: id, key: key,
                expected: expected, generation: generation, total: data.count, offset: data.count, data: "", transient: transient))
            try await frames.send(AccountWire.Request.browserMailboxWrite, commit)
            return try AccountWire.decode(WriteReply.self, from: await frames.reply(AccountWire.Reply.browserMailboxWrite)).written
        }
    }

    /// Explicitly replaces an expired durable snapshot with a small encrypted recovery value.
    /// The server accepts this only when `expected` still names the expired marker.
    public func browserReset(key: String, expected: UInt64, data: Data, generation: UInt32) async throws -> Bool {
        guard Self.validBrowserMailboxKey(key), data.count <= 4 * 1024 else { throw RemoteError.invalidMessage }
        let request = try JSONEncoder().encode(WriteRequest(action: "reset", id: "", key: key,
            expected: expected, generation: generation, total: data.count, offset: 0,
            data: data.base64URL, transient: false))
        return try await exchange { frames in
            try await frames.send(AccountWire.Request.browserMailboxWrite, request)
            return try AccountWire.decode(WriteReply.self, from: await frames.reply(AccountWire.Reply.browserMailboxWrite)).written
        }
    }

    private static func validBrowserMailboxKey(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
