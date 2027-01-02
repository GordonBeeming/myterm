import Foundation

/// Message kinds of the account protocol. The 0xa0 replies share numbers with conversation replies,
/// so a connection is only ever used for one of the two.
enum AccountWire {
    enum Request {
        static let stopSession: UInt8 = 14
        static let queryControl: UInt8 = 15
        static let capabilities: UInt8 = 16
        static let checkpointLaunch: UInt8 = 11
        static let detach: UInt8 = 10
        static let sessionDetails: UInt8 = 50
        static let getLayoutKey: UInt8 = 51
        static let layoutChanged: UInt8 = 53
        static let tunnelOpen: UInt8 = 54
        static let tunnelData: UInt8 = 55
        static let tunnelEnd: UInt8 = 56
        static let readFile: UInt8 = 57
        static let putImage: UInt8 = 58
        static let tunnelCredit: UInt8 = 59
        static let browserMailboxRead: UInt8 = 61
        static let browserMailboxWrite: UInt8 = 62
    }

    /// What a server says to one connection more than it allows. Nothing sent on it is handled.
    static let capacityRefusal = "This server has too many connections open. Close one and try again."
    /// What a server from before account features says to the account capability.
    static let incompatibleCapability = "Incompatible terminal replay capability"

    enum Reply {
        static let ready: UInt8 = 0x81
        static let end: UInt8 = 0x83
        static let control: UInt8 = 0x84
        static let capabilities: UInt8 = 0x89
        static let sessionDetails: UInt8 = 0xa0
        static let layoutKey: UInt8 = 0xa1
        static let layoutChanged: UInt8 = 0xa2
        static let tunnelOpened: UInt8 = 0xa3
        static let tunnelData: UInt8 = 0xa4
        static let tunnelEnded: UInt8 = 0xa5
        static let file: UInt8 = 0xa6
        static let image: UInt8 = 0xa7
        static let tunnelCredit: UInt8 = 0xa8
        static let browserMailboxRead: UInt8 = 0xa9
        static let browserMailboxWrite: UInt8 = 0xaa
    }

    struct Failure: Decodable { let error: String? }

    static func decode<Value: Decodable>(_ type: Value.Type, from payload: Data) throws -> Value {
        do { return try JSONDecoder().decode(type, from: payload) }
        catch { throw RemoteError.invalidResponse }
    }

    /// Throws the server's own words when a reply is a refusal.
    static func refusing(_ payload: Data) throws {
        if let reason = try decode(Failure.self, from: payload).error { throw AccountError.refused(reason) }
    }
}

/// Whole frames over one connection. One caller reads at a time.
final class AccountFrames: @unchecked Sendable {
    let stream: any AccountByteStream
    private var iterator: AsyncThrowingStream<Data, Error>.Iterator
    private var splitter = RelayFrameSplitter()
    private var ready = ArraySlice<Data>()

    init(_ stream: any AccountByteStream) {
        self.stream = stream
        iterator = stream.incoming.makeAsyncIterator()
    }

    func send(_ kind: UInt8, _ payload: Data = Data()) async throws {
        try await stream.send(NativeTerminalWire.frame(kind, payload: payload))
    }

    /// nil when the connection ends.
    func next() async throws -> (kind: UInt8, payload: Data)? {
        while ready.isEmpty {
            guard let record = try await iterator.next() else { return nil }
            ready = ArraySlice(try splitter.append(record))
        }
        guard let frame = ready.popFirst(), let kind = frame.first else { return nil }
        return (kind, Data(frame.dropFirst(5)))
    }

    /// The next frame of `kind`, passing over anything pushed in between.
    func reply(_ kind: UInt8, skipping: Set<UInt8> = [AccountWire.Reply.layoutChanged]) async throws -> Data {
        while let frame = try await next() {
            if frame.kind == kind { return frame.payload }
            if frame.kind == AccountWire.Reply.end {
                throw AccountError.refused(String(decoding: frame.payload, as: UTF8.self))
            }
            guard skipping.contains(frame.kind) else { throw RemoteError.invalidResponse }
        }
        throw RemoteError.disconnected
    }
}
