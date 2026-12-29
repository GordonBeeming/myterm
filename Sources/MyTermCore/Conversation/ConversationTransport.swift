import Foundation

public enum ConversationTransportEvent: Sendable {
    case connected
    case disconnected
    case frame(ConversationFrame)
}

/// Carries frames to and from one MyTerm server. Connection changes and frames share one stream,
/// so a frame is never read as belonging to the wrong connection.
public protocol ConversationTransport: Sendable {
    /// Consumed once. Yields `connected` before the first frame of each connection.
    var events: AsyncStream<ConversationTransportEvent> { get }
    /// Throws if the frame was not handed to the connection. A transport that queues writes must
    /// drop one whose task is cancelled, and never carry one over to a later connection.
    func send(_ frame: ConversationFrame) async throws
    /// True when frames pass through a relay route. The host can be newer than the route, so
    /// nothing new is used through one unless the route itself says it carries it. There is no
    /// default: a transport that forgot to say would pass for a direct one.
    var isRelayed: Bool { get }
}

