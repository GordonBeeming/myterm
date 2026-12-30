import Foundation

public enum ConversationTunnelAction: String, Codable, Sendable {
    case open, connected, disconnected, frame, close
}

public struct ConversationTunnelParameters: Codable, Equatable, Sendable {
    /// A peer that does not advertise this cannot decode the message and drops the connection.
    public static let capability = "conversations-v1"
    public static let maximumPayloadBytes = 65_536

    public let streamID: UUID
    public let action: ConversationTunnelAction
    public let kind: UInt8?
    public let payload: Data

    public init(
        streamID: UUID, action: ConversationTunnelAction, kind: UInt8? = nil, payload: Data = Data()
    ) {
        self.streamID = streamID
        self.action = action
        self.kind = kind
        self.payload = payload
    }

    public func validate() throws {
        switch action {
        case .frame:
            guard kind != nil, payload.count <= Self.maximumPayloadBytes else {
                throw RemoteError.invalidMessage
            }
        case .open, .connected, .disconnected, .close:
            guard kind == nil, payload.isEmpty else { throw RemoteError.invalidMessage }
        }
    }
}
