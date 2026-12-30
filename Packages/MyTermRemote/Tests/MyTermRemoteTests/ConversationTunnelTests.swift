import Foundation
import Testing

@testable import MyTermRemote

private func conversationMetadata() -> MessageMetadata {
    MessageMetadata(hostID: UUID(), runtimeID: UUID())
}

@Test func conversationTunnelRoundTripsEveryAction() throws {
    for parameters in [
        ConversationTunnelParameters(streamID: UUID(), action: .open),
        ConversationTunnelParameters(streamID: UUID(), action: .connected),
        ConversationTunnelParameters(streamID: UUID(), action: .disconnected),
        ConversationTunnelParameters(streamID: UUID(), action: .close),
        ConversationTunnelParameters(streamID: UUID(), action: .frame, kind: 3, payload: Data([1, 2])),
        ConversationTunnelParameters(streamID: UUID(), action: .frame, kind: 0),
    ] {
        let message = InnerMessage.conversationTunnel(conversationMetadata(), parameters)
        #expect(message.kind == .conversationTunnel)
        #expect(try InnerMessageCodec.decode(InnerMessageCodec.encode(message)) == message)
    }
}

@Test func conversationTunnelLargestFrameFitsOneMessage() throws {
    let metadata = MessageMetadata(
        requestID: UUID(), hostID: UUID(), runtimeID: UUID(), sessionID: UUID(), workspaceID: UUID(),
        folderID: UUID(), groupID: UUID(), tabID: UUID())
    let message = InnerMessage.conversationTunnel(
        metadata,
        .init(
            streamID: UUID(), action: .frame, kind: .max,
            payload: Data(repeating: 0xff, count: ConversationTunnelParameters.maximumPayloadBytes)))
    let encoded = try InnerMessageCodec.encode(message)
    #expect(encoded.count <= InnerMessageCodec.maximumBytes)
    #expect(try InnerMessageCodec.decode(encoded) == message)
}

@Test func conversationTunnelRejectsInvalidParameters() {
    var invalid = [
        ConversationTunnelParameters(streamID: UUID(), action: .frame, payload: Data([1])),
        ConversationTunnelParameters(
            streamID: UUID(), action: .frame, kind: 1,
            payload: Data(repeating: 0, count: ConversationTunnelParameters.maximumPayloadBytes + 1)),
    ]
    for action in [ConversationTunnelAction.open, .connected, .disconnected, .close] {
        invalid.append(.init(streamID: UUID(), action: action, kind: 1))
        invalid.append(.init(streamID: UUID(), action: action, payload: Data([1])))
    }
    for parameters in invalid {
        #expect(throws: RemoteError.invalidMessage) { try parameters.validate() }
        #expect(throws: RemoteError.self) {
            try InnerMessageCodec.encode(.conversationTunnel(conversationMetadata(), parameters))
        }
    }
    #expect(throws: RemoteError.invalidMessage) {
        try InnerMessage.conversationTunnel(.init(hostID: UUID()), .init(streamID: UUID(), action: .open))
            .validate()
    }
}

@Test func conversationAttachCommandNamesAWorkspaceAndPaneWithAnOptionalTab() throws {
    let parameters = CommandParameters(operation: .conversationAttach, payload: Data("{}".utf8))
    for tabID in [UUID(), nil] {
        let message = InnerMessage.command(
            .init(requestID: UUID(), hostID: UUID(), workspaceID: UUID(), groupID: UUID(), tabID: tabID),
            parameters)
        #expect(try InnerMessageCodec.decode(InnerMessageCodec.encode(message)) == message)
    }
    for metadata in [
        MessageMetadata(requestID: UUID(), hostID: UUID(), workspaceID: UUID(), tabID: UUID()),
        MessageMetadata(requestID: UUID(), hostID: UUID(), groupID: UUID(), tabID: UUID()),
        MessageMetadata(hostID: UUID(), workspaceID: UUID(), groupID: UUID()),
    ] {
        #expect(throws: RemoteError.invalidMessage) {
            try InnerMessage.command(metadata, parameters).validate()
        }
    }
}
