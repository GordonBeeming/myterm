import CryptoKit
import Foundation
import Testing
@testable import MyTermRemote

@Test func relayFrameRoundTripsAndRejectsMalformedSizes() throws {
    let connectionID = UUID()
    let frame = try RelayFrame(connectionID: connectionID, payload: Data([1, 2, 3]))
    #expect(try RelayFrame.decode(frame.encoded()) == frame)
    #expect(throws: RemoteError.invalidMessage) { try RelayFrame.decode(Data(repeating: 0, count: 17)) }
    #expect(throws: RemoteError.invalidMessage) { try RelayFrame.decode(Data([2]) + Data(repeating: 0, count: 17)) }
    #expect(throws: RemoteError.messageTooLarge) {
        try RelayFrame(connectionID: connectionID,
                       payload: Data(repeating: 0, count: RelayFrame.maximumBytes)).encoded()
    }
}

@Test func relayApplicationPacketsAreTypedAndBounded() async throws {
    let host = P256.KeyAgreement.PrivateKey()
    let phone = P256.KeyAgreement.PrivateKey()
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.test")))
    let registry = PairingRegistry()
    let ticket = try await registry.begin(relay: relay, hostID: UUID(), hostName: "Mac",
                                          hostPublicKey: host.publicKey)
    let proposal = PairingProposal(ticketID: ticket.ticketID, secret: ticket.secret,
                                   clientDeviceID: UUID(), clientPublicKey: phone.publicKey.x963Representation,
                                   clientNotificationSigningPublicKey: P256.Signing.PrivateKey().publicKey.x963Representation,
                                   clientName: "Phone")
    let sealed = try PairingCrypto.sealProposal(proposal, ticket: ticket)
    let packet = RelayApplicationPacket.pairingProposal(sealed)
    #expect(try RelayApplicationPacket.decode(packet.encoded()) == packet)
    #expect(throws: RemoteError.invalidMessage) {
        try RelayApplicationPacket.decode(Data("plaintext".utf8))
    }
}

@Test func relayControlMessagesDecodeStrictKnownShapes() throws {
    let connectionID = UUID()
    let hostID = UUID()
    let ready = Data("""
        {"type":"ready","protocol":1,"connection_id":"\(connectionID)","host_id":"\(hostID)","role":"client","max_frame_bytes":1048576,"heartbeat_seconds":20}
        """.utf8)
    #expect(try RelayControlEvent.decode(ready) == .ready(RelayReady(
        protocolVersion: 1, connectionID: connectionID, hostID: hostID, role: .client,
        maxFrameBytes: 1_048_576, heartbeatSeconds: 20
    )))
    // A control message this build has no case for is carried rather than refused. Refusing it
    // closed the connection, so a relay could not add a control message without cutting off every
    // peer that predated it.
    #expect(try RelayControlEvent.decode(Data("{\"type\":\"offline\"}".utf8))
            == .unrecognised(type: "offline"))
    // A malformed message of a known type is still a fault.
    #expect(throws: RemoteError.invalidMessage) {
        try RelayControlEvent.decode(Data("{\"type\":\"peer\"}".utf8))
    }
}

/// The relay replies with this when a frame names a peer that has gone, which is the ordinary
/// outcome of a phone disconnecting while a pane was still producing output. It used to decode as
/// an unknown type, which closed the host's own relay connection with a protocol error.
@Test func aRelayReportedErrorDecodesRatherThanClosingTheConnection() throws {
    #expect(try RelayControlEvent.decode(Data("{\"type\":\"error\",\"code\":\"invalid_destination\"}".utf8))
            == .failure(RelayFailure(code: RelayFailure.invalidDestination)))
    #expect(try RelayControlEvent.decode(Data("{\"type\":\"error\",\"code\":\"auth_unavailable\"}".utf8))
            == .failure(RelayFailure(code: RelayFailure.authenticationUnavailable)))
}

/// The relay reports the expiry it is counting this connection down to, and moves it only when it
/// acknowledges a refresh. A peer that schedules its next refresh against its own token instead
/// sleeps past a refusal, because refreshing advances the local expiry whether the relay took the
/// new token or not.
@Test func readyCarriesTheExpiryTheRelayIsHolding() throws {
    let connectionID = UUID()
    let hostID = UUID()
    let withExpiry = Data("""
        {"type":"ready","protocol":1,"connection_id":"\(connectionID)","host_id":"\(hostID)","role":"host","max_frame_bytes":1048576,"heartbeat_seconds":20,"auth_refresh":true,"expires_at":1791200000}
        """.utf8)
    guard case .ready(let ready) = try RelayControlEvent.decode(withExpiry) else {
        Issue.record("expected a ready message")
        return
    }
    #expect(ready.expiresAt == 1_791_200_000)
    #expect(ready.supportsAuthRefresh)

    // A relay that does not report one leaves it absent rather than reading as the epoch.
    let withoutExpiry = Data("""
        {"type":"ready","protocol":1,"connection_id":"\(connectionID)","host_id":"\(hostID)","role":"host","max_frame_bytes":1048576,"heartbeat_seconds":20}
        """.utf8)
    guard case .ready(let older) = try RelayControlEvent.decode(withoutExpiry) else {
        Issue.record("expected a ready message")
        return
    }
    #expect(older.expiresAt == nil)
    #expect(try older.validate(expectedHostID: hostID, expectedRole: .host) == ())
}

@Test func typedInnerMessagesUseSnakeCaseAndRoundTrip() throws {
    let hostID = UUID()
    let runtimeID = UUID()
    let sessionID = UUID()
    let metadata = MessageMetadata(requestID: UUID(), hostID: hostID, runtimeID: runtimeID,
                                   sessionID: sessionID, workspaceID: UUID(), groupID: UUID(), tabID: UUID())
    let generation = UUID()
    let agreementKey = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
    let signingKey = P256.Signing.PrivateKey().publicKey.x963Representation
    let messages: [InnerMessage] = [
        .hello(metadata, HelloParameters(phase: .response, generation: generation, deviceID: UUID(),
                                         agreementPublicKey: agreementKey,
                                         notificationSigningPublicKey: signingKey,
                                         applicationEpoch: UUID(),
                                         challenge: Data(repeating: 1, count: 32),
                                         response: Data(repeating: 2, count: 32),
                                         capabilities: ["checkpoint-v1"])),
        .workspaceRequest(metadata, WorkspaceRequestParameters(afterRevision: 2)),
        .workspaces(metadata, WorkspacesParameters(generation: generation, revision: 3,
                                                   model: Data("model".utf8))),
        .command(metadata, CommandParameters(operation: .tabSplit, payload: Data("split".utf8))),
        .command(metadata, CommandParameters(operation: .workspaceMove, payload: Data("move".utf8))),
        .command(metadata, CommandParameters(operation: .terminalAbortImage, payload: Data("abort".utf8))),
        .commandResult(metadata, CommandResultParameters(succeeded: true, result: Data("ok".utf8))),
        .attach(metadata, AttachParameters(afterSequence: 4)),
        .detach(metadata, DetachParameters()),
        .checkpointChunk(metadata, CheckpointChunkParameters(
            transferID: UUID(), generation: generation, sequence: 5, chunkIndex: 0,
            chunkCount: 1, totalBytes: 2, bytes: Data("cp".utf8)
        )),
        .output(metadata, OutputParameters(generation: generation, sequence: 6, bytes: Data("out".utf8))),
        .input(metadata, InputParameters(leaseID: UUID(), generation: generation,
                                         bytes: Data("in".utf8))),
        .resize(metadata, ResizeParameters(leaseID: UUID(), generation: generation,
                                           columns: 120, rows: 40)),
        .controlRequest(metadata, ControlRequestParameters(action: .acquire)),
        .controlRequest(metadata, ControlRequestParameters(action: .takeover, leaseID: UUID(),
                                                           observed: ObservedControl(leaseID: UUID()))),
        .controlRequest(metadata, ControlRequestParameters(action: .takeover,
                                                           observed: ObservedControl(leaseID: nil))),
        .controlState(metadata, ControlStateParameters(controllerConnectionID: UUID(), leaseID: UUID(),
                                                       expiresAt: .now, generation: generation,
                                                       columns: 120, rows: 40)),
        .activity(metadata, ActivityParameters(state: "awaitingInput", occurredAt: .now)),
        .error(metadata, ErrorParameters(code: "closed", message: "Session closed", retryable: false)),
    ]
    for message in messages {
        let data = try InnerMessageCodec.encode(message)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("\"host_id\""))
        #expect(json.contains("\"parameters\""))
        #expect(try InnerMessageCodec.decode(data) == message)
    }
    let missingWorkspace = MessageMetadata(
        requestID: UUID(),
        hostID: hostID,
        runtimeID: runtimeID
    )
    #expect(throws: RemoteError.invalidMessage) {
        try InnerMessageCodec.encode(.command(
            missingWorkspace,
            CommandParameters(operation: .workspaceMove, payload: Data("move".utf8))
        ))
    }
}

@Test func helloChallengeResponseAndAcknowledgementCorrelate() throws {
    let clientAgreement = P256.KeyAgreement.PrivateKey()
    let hostAgreement = P256.KeyAgreement.PrivateKey()
    let clientSigning = P256.Signing.PrivateKey()
    let hostSigning = P256.Signing.PrivateKey()
    let challenge = HelloHandshake.challenge(deviceID: UUID(), agreementKey: clientAgreement.publicKey,
                                             notificationSigningKey: clientSigning.publicKey,
                                             capabilities: ["checkpoint-v1"])
    let response = try HelloHandshake.response(to: challenge, hostDeviceID: UUID(),
                                               agreementKey: hostAgreement.publicKey,
                                               notificationSigningKey: hostSigning.publicKey,
                                               capabilities: ["checkpoint-v1"])
    try HelloHandshake.validate(response: response, to: challenge,
                                pinnedHostAgreementKey: hostAgreement.publicKey,
                                pinnedHostNotificationSigningKey: hostSigning.publicKey)
    let acknowledgement = try HelloHandshake.acknowledgement(to: response, client: challenge)
    try HelloHandshake.validate(acknowledgement: acknowledgement, to: response,
                                pinnedClientAgreementKey: clientAgreement.publicKey,
                                pinnedClientNotificationSigningKey: clientSigning.publicKey)
    var wrong = response.challenge ?? Data()
    wrong[wrong.startIndex] ^= 1
    let replayed = HelloParameters(phase: .acknowledgement, generation: challenge.generation,
                                   deviceID: challenge.deviceID,
                                   agreementPublicKey: challenge.agreementPublicKey,
                                   notificationSigningPublicKey: challenge.notificationSigningPublicKey,
                                   applicationEpoch: response.applicationEpoch,
                                   challenge: nil, response: wrong,
                                   capabilities: challenge.capabilities)
    #expect(throws: RemoteError.wrongPeer) {
        try HelloHandshake.validate(acknowledgement: replayed, to: response,
                                    pinnedClientAgreementKey: clientAgreement.publicKey,
                                    pinnedClientNotificationSigningKey: clientSigning.publicKey)
    }
}

@Test func compactEncryptedEnvelopeIsBoundedAndTamperFails() async throws {
    let senderKey = P256.KeyAgreement.PrivateKey()
    let receiverKey = P256.KeyAgreement.PrivateKey()
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.test")))
    let binding = ChannelBinding(relay: relay, accountID: UUID(), hostID: UUID(), runtimeID: UUID(), epoch: UUID(),
                                 senderID: UUID(), recipientID: UUID(), direction: .clientToHost)
    let sender = AuthenticatedSender(identity: senderKey, pinnedPeer: receiverKey.publicKey, binding: binding)
    let receiver = AuthenticatedReceiver(identity: receiverKey, pinnedPeer: senderKey.publicKey, binding: binding)
    let sealed = try await sender.seal(Data("secure".utf8))
    var encoded = try sealed.encoded()
    encoded[encoded.index(before: encoded.endIndex)] ^= 1
    let tampered = try EncryptedEnvelope.decode(encoded, binding: binding)
    await #expect(throws: RemoteError.wrongPeer) { try await receiver.open(tampered) }
    #expect(throws: RemoteError.messageTooLarge) {
        try EncryptedEnvelope.decode(data: Data(repeating: 0, count: RelayFrame.maximumBytes + 1))
    }
}

@Test func closeCodesReportTheRealFailureRatherThanProtocolError() {
    #expect(RelayWebSocketClient.closeCode(for: nil) == .normalClosure)
    #expect(RelayWebSocketClient.closeCode(for: RemoteError.invalidMessage) == .protocolError)
    #expect(RelayWebSocketClient.closeCode(for: RemoteError.messageTooLarge) == .messageTooBig)
    #expect(RelayWebSocketClient.closeCode(for: RemoteError.disconnected) == .goingAway)
    #expect(RelayWebSocketClient.closeCode(for: RemoteError.authenticationRevoked) == .policyViolation)
    // A transport error is not the peer breaking protocol, and calling it one sent every cause to
    // the relay's log as "protocol error", which is how this went undiagnosed.
    #expect(RelayWebSocketClient.closeCode(for: URLError(.networkConnectionLost)) == .goingAway)
}

@Test func controlRequestFromAnOlderClientCarriesNoObservedControl() throws {
    let json = Data(#"{"action":"takeover","lease_id":null}"#.utf8)
    let request = try JSONDecoder().decode(ControlRequestParameters.self, from: json)
    #expect(request.action == .takeover)
    #expect(request.observed == nil, "An explicit Take control always applies")
}

@Test func observedControlMatchesOnlyTheCurrentLease() {
    let lease = UUID()
    #expect(ObservedControl(leaseID: lease).matches(currentLeaseID: lease))
    #expect(!ObservedControl(leaseID: lease).matches(currentLeaseID: UUID()))
    #expect(!ObservedControl(leaseID: lease).matches(currentLeaseID: nil))
    #expect(ObservedControl(leaseID: nil).matches(currentLeaseID: nil), "The Mac itself had control")
    #expect(!ObservedControl(leaseID: nil).matches(currentLeaseID: lease))
}
