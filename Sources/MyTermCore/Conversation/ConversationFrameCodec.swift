import Foundation

/// 1 byte kind, 4 byte big-endian payload length, JSON payload: the terminal framing.
public struct ConversationFrame: Hashable, Sendable {
    public var kind: UInt8
    public var payload: Data

    public init(kind: UInt8, payload: Data) {
        self.kind = kind
        self.payload = payload
    }
}

public enum ConversationFrameError: Error, Equatable, Sendable {
    case payloadTooLarge(Int)
    case invalidPart(String)
    case joinedTooLarge
}

public enum ConversationFrameCodec {
    static let headerLength = 5

    public static func encode(_ frame: ConversationFrame) throws -> Data {
        guard frame.payload.count <= ConversationProtocol.maximumPayloadLength else {
            throw ConversationFrameError.payloadTooLarge(frame.payload.count)
        }
        var data = Data(capacity: headerLength + frame.payload.count)
        data.append(frame.kind)
        withUnsafeBytes(of: UInt32(frame.payload.count).bigEndian) { data.append(contentsOf: $0) }
        data.append(frame.payload)
        return data
    }

    public static func frame<Body: ConversationRequestBody>(_ body: Body, id: String) throws -> ConversationFrame {
        let payload = try encoder().encode(Envelope(id: id, body: body))
        guard payload.count <= ConversationProtocol.maximumPayloadLength else {
            throw ConversationFrameError.payloadTooLarge(payload.count)
        }
        return ConversationFrame(kind: Body.kind.rawValue, payload: payload)
    }

    public static func frame(_ kind: ConversationReplyKind, _ value: some Encodable) throws -> ConversationFrame {
        ConversationFrame(kind: kind.rawValue, payload: try encoder().encode(value))
    }

    /// Splits a reply too big for one frame into part frames.
    public static func split(_ frame: ConversationFrame, key: String) throws -> [ConversationFrame] {
        guard frame.payload.count > ConversationProtocol.partThreshold else { return [frame] }
        guard frame.payload.count <= ConversationProtocol.maximumJoinedLength else {
            throw ConversationFrameError.joinedTooLarge
        }
        // Base64 grows a slice by a third, and the envelope needs room beside it.
        let sliceLength = 45_000
        let bytes = Data(frame.payload)
        let offsets = Array(stride(from: 0, to: bytes.count, by: sliceLength))
        return try offsets.enumerated().map { index, offset in
            let chunk = bytes.subdata(in: offset..<min(offset + sliceLength, bytes.count))
            return try self.frame(.part, ConversationPart(key: key, index: index, count: offsets.count,
                                                          kind: frame.kind, chunk: chunk))
        }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }

    private struct Envelope<Body: Encodable>: Encodable {
        let id: String
        let body: Body

        private enum CodingKeys: String, CodingKey { case id }

        func encode(to encoder: Encoder) throws {
            try body.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
        }
    }
}

/// Turns a byte stream, in whatever chunks it arrives, into frames. One per connection:
/// after an error the stream has no known frame boundary, so it keeps throwing.
public struct ConversationFrameDecoder: Sendable {
    private var buffer = Data()
    private var failure: ConversationFrameError?

    public init() {}

    public mutating func append(_ data: Data) throws -> [ConversationFrame] {
        if let failure { throw failure }
        buffer.append(data)
        var frames: [ConversationFrame] = []
        var start = buffer.startIndex
        while buffer.endIndex - start >= ConversationFrameCodec.headerLength {
            let length = buffer[(start + 1)..<(start + ConversationFrameCodec.headerLength)]
                .reduce(0) { $0 << 8 | Int($1) }
            guard length <= ConversationProtocol.maximumPayloadLength else {
                let error = ConversationFrameError.payloadTooLarge(length)
                failure = error
                buffer = Data()
                throw error
            }
            let payloadStart = start + ConversationFrameCodec.headerLength
            guard buffer.endIndex - payloadStart >= length else { break }
            frames.append(ConversationFrame(kind: buffer[start],
                                            payload: Data(buffer[payloadStart..<(payloadStart + length)])))
            start = payloadStart + length
        }
        if start != buffer.startIndex { buffer = Data(buffer[start...]) }
        return frames
    }
}

/// Joins part frames back into the reply they were cut from.
public struct ConversationPartAssembler: Sendable {
    static let abandonedAfter = 64
    /// Servers cut 45,000 byte slices, so the largest reply needs well under this many.
    static let maximumParts = 64
    static let maximumPendingLength = 4 * ConversationProtocol.maximumJoinedLength

    private struct Partial: Sendable {
        let kind: UInt8
        let count: Int
        let order: Int
        var chunks: [Int: Data] = [:]
        var length = 0
    }

    private var partials: [String: Partial] = [:]
    private var newestOrder = 0

    public init() {}

    var pendingKeys: Int { partials.count }
    var pendingLength: Int { partials.values.reduce(0) { $0 + $1.length } }

    private mutating func evictOverBudget() {
        while pendingLength > Self.maximumPendingLength,
              let oldest = partials.min(by: { $0.value.order < $1.value.order }) {
            partials[oldest.key] = nil
        }
    }

    /// Returns a whole frame: the one given if it is not a part, the joined one when the last
    /// part arrives, and nil while parts are outstanding.
    public mutating func accept(_ frame: ConversationFrame) throws -> ConversationFrame? {
        guard frame.kind == ConversationReplyKind.part.rawValue else { return frame }
        let part = try JSONDecoder().decode(ConversationPart.self, from: frame.payload)
        guard part.count > 0, part.count <= Self.maximumParts, !part.chunk.isEmpty,
              part.index >= 0, part.index < part.count, part.kind != ConversationReplyKind.part.rawValue else {
            throw ConversationFrameError.invalidPart(part.key)
        }
        var partial: Partial
        if let existing = partials[part.key] {
            partial = existing
            guard existing.kind == part.kind, existing.count == part.count else {
                partials[part.key] = nil
                throw ConversationFrameError.invalidPart(part.key)
            }
        } else {
            newestOrder += 1
            partial = Partial(kind: part.kind, count: part.count, order: newestOrder)
            partials = partials.filter { newestOrder - $0.value.order < Self.abandonedAfter }
        }
        partial.length += part.chunk.count - (partial.chunks[part.index]?.count ?? 0)
        guard partial.length <= ConversationProtocol.maximumJoinedLength else {
            partials[part.key] = nil
            throw ConversationFrameError.joinedTooLarge
        }
        partial.chunks[part.index] = part.chunk
        guard partial.chunks.count == partial.count else {
            partials[part.key] = partial
            evictOverBudget()
            return nil
        }
        partials[part.key] = nil
        var payload = Data(capacity: partial.length)
        for index in 0..<partial.count {
            guard let chunk = partial.chunks[index] else { throw ConversationFrameError.invalidPart(part.key) }
            payload.append(chunk)
        }
        return ConversationFrame(kind: partial.kind, payload: payload)
    }
}
