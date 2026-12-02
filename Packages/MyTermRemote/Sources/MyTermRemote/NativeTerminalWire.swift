import Foundation

/// Framing shared by native terminal connections to the Rust session owner.
public enum NativeTerminalWire {
    public static let maximumRecord = 16 * 1_024
    public static let maximumFrame = 65_536

    public struct Controller: Equatable, Sendable {
        public let owner: UUID?
        public let revision: UInt64
        public let ownerConnected: Bool

        public init(owner: UUID?, revision: UInt64, ownerConnected: Bool) {
            self.owner = owner
            self.revision = revision
            self.ownerConnected = ownerConnected
        }
    }

    public static func recordLength(_ header: Data) throws -> Int {
        guard header.count == 2 else { throw RemoteError.invalidMessage }
        let length = integer(header)
        guard length <= maximumRecord else { throw RemoteError.messageTooLarge }
        return Int(length)
    }

    public static func frame(_ kind: UInt8, payload: Data) throws -> Data {
        guard payload.count <= maximumFrame else { throw RemoteError.messageTooLarge }
        var length = UInt32(payload.count).bigEndian
        return Data([kind]) + withUnsafeBytes(of: &length) { Data($0) } + payload
    }

    public static func frameHeader(_ header: Data) throws -> (kind: UInt8, length: Int) {
        guard header.count == 5, let kind = header.first else { throw RemoteError.invalidMessage }
        let length = integer(header.dropFirst())
        guard length <= maximumFrame else { throw RemoteError.messageTooLarge }
        return (kind, Int(length))
    }

    public static func controller(_ payload: Data) throws -> Controller {
        guard payload.count == 25, let connected = payload.last, connected <= 1 else {
            throw RemoteError.invalidMessage
        }
        let ownerBytes = payload.prefix(16)
        let unowned = !ownerBytes.contains { $0 != 0 }
        guard !unowned || connected == 0 else { throw RemoteError.invalidMessage }
        return Controller(owner: unowned ? nil : uuid(ownerBytes),
                          revision: integer(payload.dropFirst(16).prefix(8)), ownerConnected: connected == 1)
    }

    public static func expectedController(_ controller: Controller) -> Data {
        var revision = controller.revision.bigEndian
        return (controller.owner.map(uuidBytes) ?? Data(count: 16))
            + withUnsafeBytes(of: &revision) { Data($0) }
    }

    static func integer<S: Sequence>(_ bytes: S) -> UInt64 where S.Element == UInt8 {
        bytes.reduce(0) { ($0 << 8) | UInt64($1) }
    }

    static func uuid<S: DataProtocol>(_ bytes: S) -> UUID {
        Data(bytes).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    static func uuidBytes(_ uuid: UUID) -> Data {
        var bytes = uuid.uuid
        return withUnsafeBytes(of: &bytes) { Data($0) }
    }
}
