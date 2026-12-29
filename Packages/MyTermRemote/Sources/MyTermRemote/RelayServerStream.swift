import Foundation

/// The bytes of one relay connection to a MyTerm server, both directions.
public protocol RelayServerByteStream: Sendable {
    var incoming: AsyncThrowingStream<Data, Error> { get }
    /// Each call carries whole frames.
    func send(_ bytes: Data) async throws
}

extension RelayTerminalByteChannel: RelayServerByteStream {}

/// Opens a relay connection, runs `use` over it and closes it when `use` returns or throws.
public typealias RelayServerOpener = @Sendable (
    _ use: @escaping @Sendable (any RelayServerByteStream) async throws -> Void
) async throws -> Void

/// A conversation frame as it crosses the relay. The payload is opaque to this package.
public struct RelayConversationFrame: Hashable, Sendable {
    public static let requestKinds: ClosedRange<UInt8> = 24...40
    public static let replyKinds: ClosedRange<UInt8> = 0xA0...0xA5
    static let helloReplyKind: UInt8 = 0xA0

    public let kind: UInt8
    public let payload: Data

    public init(kind: UInt8, payload: Data) {
        self.kind = kind
        self.payload = payload
    }
}

/// Cuts a byte stream, in whatever records it arrives, into whole frames including their headers.
struct RelayFrameSplitter {
    private var buffer = Data()

    mutating func append(_ record: Data) throws -> [Data] {
        buffer.append(record)
        var frames: [Data] = []
        var start = buffer.startIndex
        while buffer.endIndex - start >= 5 {
            let header = try NativeTerminalWire.frameHeader(Data(buffer[start..<(start + 5)]))
            let end = start + 5 + header.length
            guard end <= buffer.endIndex else { break }
            frames.append(Data(buffer[start..<end]))
            start = end
        }
        if start != buffer.startIndex { buffer = Data(buffer[start...]) }
        return frames
    }
}
