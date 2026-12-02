import Foundation

/// What the running MyTerm server said about a privacy permission, or why it could not say.
///
/// macOS attributes a shell's requests to the server that launched it, so the app's own grant
/// is never an acceptable stand-in for these answers.
public enum ServerPermissionAnswer: Equatable, Sendable {
    case status(SystemPermissionStatus)
    /// The server rejected the request as unknown: it predates permission reporting.
    case serverPredatesReporting
    /// No server answered, or it answered something outside the protocol.
    case unavailable

    /// The status the permissions panel shows for this answer.
    public var panelStatus: SystemPermissionStatus {
        switch self {
        case let .status(status): status
        case .serverPredatesReporting: .restartRequired
        case .unavailable: .unknown
        }
    }

    private static let unrecognisedRequestMessage = Data("Start or attach to a terminal session first".utf8)

    /// The request frame payload: `[action, permission]`, where action 1 also asks macOS to prompt.
    public static func requestPayload(for permission: SystemPermission, requesting: Bool) -> Data? {
        permission.serverWireID.map { Data([requesting ? 1 : 0, $0]) }
    }

    /// Interprets the frame an older or newer server sent in answer to a status request.
    /// - Parameters:
    ///   - payload: The reply payload, `[permission, state]`.
    ///   - endedWith: The message the server ended the connection with instead of replying, if any.
    public static func decode(replyPayload payload: Data, for permission: SystemPermission, endedWith message: Data? = nil) -> Self {
        if let message {
            // A server that doesn't know the request rejects it as an unrecognised first message.
            return message == unrecognisedRequestMessage ? .serverPredatesReporting : .unavailable
        }
        guard payload.count == 2, payload[payload.startIndex] == permission.serverWireID,
              let status = SystemPermissionStatus(serverWireState: payload[payload.startIndex + 1]) else {
            return .unavailable
        }
        return .status(status)
    }
}
