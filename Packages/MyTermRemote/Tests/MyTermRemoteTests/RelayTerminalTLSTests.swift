#if os(macOS)
import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import MyTermRemote

@Test
func nativeRelayCarrierMatchesRustGenerationFormatAndDropsStaleReplies() throws {
    let generation = try #require(UUID(uuidString: "00010203-0405-0607-0809-0A0B0C0D0E0F"))
    let carrier = NativeRelayCarrier(generation: generation)
    let clientHello = Data([0x16, 0x03, 0x01])
    #expect(carrier.frame(clientHello, starts: true) == Data([1] + Array(UInt8(0)...15) + Array(clientHello)))
    #expect(carrier.serverCiphertext(carrier.frame(clientHello, starts: true)) == nil)
    #expect(carrier.serverCiphertext(carrier.frame(clientHello, starts: false)) == clientHello)
    let oldServer = NativeRelayCarrier(generation: UUID())
    #expect(carrier.serverCiphertext(oldServer.frame(clientHello, starts: false)) == nil)
}

@Test
func nativeRelayLeaseCannotReplaceAnActiveEndpointSocket() throws {
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example")))
    let account = try CloudflareRelayAccount(id: UUID(), anchor: String(repeating: "a", count: 64))
    let key = CloudflareRelayEndpointKey()
    let scope = RelayEndpointSocketLease.Scope(client: CloudflareRelayClient(relay: relay), account: account, key: key)
    let existing = try RelayEndpointSocketLease.beginLegacy(scope)
    #expect(throws: RemoteError.connectionInUse) { try RelayEndpointSocketLease.beginNative(scope) }
    RelayEndpointSocketLease.endLegacy(scope, token: existing)
    let native = try RelayEndpointSocketLease.beginNative(scope)
    defer { RelayEndpointSocketLease.endNative(scope, token: native) }
    #expect(throws: RemoteError.connectionInUse) { try RelayEndpointSocketLease.beginLegacy(scope) }
    #expect(throws: RemoteError.connectionInUse) { try RelayEndpointSocketLease.beginNative(scope) }
}

@Test
func nativeOwnerPreservesBacklogFailureWhenCheckpointAckRacesWithStreamEnd() async throws {
    let (ackStarted, markAckStarted) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let (ackMayFinish, resumeAck) = AsyncStream<Void>.makeStream()
    let (owner, incoming) = try await fixtureOwner(onCheckpointApplied: {
        markAckStarted.yield(true)
        for await _ in ackMayFinish {}
    })
    let acknowledgment = Task {
        defer { markAckStarted.finish() }
        try await owner.acknowledgeCheckpoint(40)
    }
    defer {
        resumeAck.finish()
        acknowledgment.cancel()
    }
    let didStart = await ackStarted.first { $0 }
    try #require(didStart == true)

    incoming.yield(try NativeTerminalWire.frame(0x91, payload: Data()))
    incoming.finish()
    await #expect(throws: RemoteError.terminalOutputBehind) { try await owner.nextEvent() }
    resumeAck.finish()
    await #expect(throws: RemoteError.terminalOutputBehind) { try await acknowledgment.value }
    await #expect(throws: RemoteError.controlDenied) { try await owner.sendInput(Data([1])) }
}

@Test
func nativeOwnerDrainsBufferedNoticeBeforeFailedHeartbeatEndsHalfOpenStream() async throws {
    let notice = try NativeTerminalWire.frame(0x91, payload: Data())
    let (records, writer) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(16))
    let (terminated, signalTermination) = AsyncStream<Void>.makeStream()
    writer.onTermination = { _ in signalTermination.finish() }
    writer.yield(notice)

    await #expect(throws: RemoteError.disconnected) {
        try await RelayTerminalTLS.consumeWithHeartbeat(receiveOwnerEvents: true, records: writer,
                                                        heartbeatInterval: .zero, drainGrace: .zero) {
            throw RemoteError.disconnected
        } use: {
            // Model checkpoint import still occupying the consumer after the grace has elapsed.
            for await _ in terminated {}
            var reader = records.makeAsyncIterator()
            let queuedNotice = try await reader.next()
            #expect(queuedNotice == notice)
            _ = try await reader.next()
        }
    }
}

@Test
func legacyRelayHeartbeatPropagatesWriteFailureWithoutWaitingForInboundEOF() async throws {
    let (records, writer) = AsyncThrowingStream<Data, Error>.makeStream()
    await #expect(throws: RemoteError.disconnected) {
        try await RelayTerminalTLS.consumeWithHeartbeat(receiveOwnerEvents: false, records: writer,
                                                        heartbeatInterval: .zero) {
            throw RemoteError.disconnected
        } use: {
            for try await _ in records {}
        }
    }
}

@Test(arguments: [39, 40, 42])
func nativeOwnerDistinguishesInvalidSequencesFromAMissedOutput(_ sequence: UInt8) async throws {
    let event = try NativeTerminalWire.frame(0x8a, payload: Data([0, 0, 0, 0, 0, 0, 0, sequence, 65]))
    let (owner, _) = try await fixtureOwner(endingWith: event)
    let expected: RemoteError = sequence <= 40 ? .invalidMessage : .terminalOutputBehind
    await #expect(throws: expected) { try await owner.nextEvent() }
    await #expect(throws: expected) { try await owner.acknowledgeCheckpoint(40) }
}

private func fixtureOwner(
    endingWith event: Data? = nil,
    onCheckpointApplied: (@Sendable () async -> Void)? = nil
) async throws -> (NativeRelayTerminalOwner, AsyncThrowingStream<Data, Error>.Continuation) {
    let sessionID = UUID()
    let clientID = UUID()
    let controller = NativeTerminalWire.Controller(owner: clientID, revision: 1, ownerConnected: true)
    let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
    let attachment = try [
        NativeTerminalWire.frame(0x8a, payload: Data([2]) + NativeTerminalWire.uuidBytes(sessionID)),
        NativeTerminalWire.frame(0x81, payload: Data([0, 0, 0, 2, 0, 0, 0, 3, 1])),
        NativeTerminalWire.frame(0x84, payload: NativeTerminalWire.expectedController(controller) + Data([1])),
        NativeTerminalWire.frame(0x86, payload: Data([0, 0, 0, 0, 0, 0, 0, 40, 0, 0, 0, 1])),
        NativeTerminalWire.frame(0x87, payload: Data([42])),
    ]
    for frame in attachment { continuation.yield(frame) }
    if let event {
        continuation.yield(event)
        continuation.finish()
    }
    let owner = NativeRelayTerminalOwner(incoming: stream, clientID: clientID) { request in
        let header = try NativeTerminalWire.frameHeader(Data(request.prefix(5)))
        switch header.kind {
        case 20: #expect(request.dropFirst(5) == Data(count: 16))
        case 13:
            #expect(request.dropFirst(5) == Data([0, 0, 0, 0, 0, 0, 0, 40]))
            let applied = try #require(onCheckpointApplied)
            await applied()
        default: #expect(header.kind == 18)
        }
    }
    let sessions = try await owner.sessions()
    #expect(sessions == [sessionID])
    let attached = try await owner.attach(sessionID: sessionID)
    #expect(attached.checkpointSequence == 40)
    #expect(attached.controller == controller)
    return (owner, continuation)
}
#endif
