#if os(macOS)
import CryptoKit
import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSL
import os
import Testing
import X509
@testable import MyTermRemote

@Test(.timeLimit(.minutes(1)))
func lanesToSeveralServersShareOneSocketAndStayApart() async throws {
    let one = echoServer("one:"), two = echoServer("two:")
    let relay = FakeLaneRelay([one, two])
    let shared = laneConnection(relay)
    let a = AccountFrames(try await shared.openLane(to: one.record))
    let b = AccountFrames(try await shared.openLane(to: two.record))
    let c = AccountFrames(try await shared.openLane(to: one.record))
    async let first = roundTrip(a, "a")
    async let second = roundTrip(b, "b")
    async let third = roundTrip(c, String(repeating: "c", count: 40_000))
    #expect(try await first == "one:a")
    #expect(try await second == "two:b")
    #expect(try await third == "one:" + String(repeating: "c", count: 40_000))
    #expect(await relay.connects == 1)
    await shared.close()
}

@Test(.timeLimit(.minutes(1)))
func anUnreachableServerDoesNotDisturbAnother() async throws {
    let one = echoServer("one:"), two = echoServer("two:")
    let relay = FakeLaneRelay([one, two])
    let shared = laneConnection(relay)
    let a = try await shared.openLane(to: one.record)
    let b = AccountFrames(try await shared.openLane(to: two.record))
    await relay.takeOffline(one)
    let frames = AccountFrames(a)
    await #expect(throws: (any Error).self) { _ = try await roundTrip(frames, "a") }
    var states = a.states.makeAsyncIterator()
    #expect(await states.next() == .open)
    guard case .closed = await states.next() else {
        Issue.record("The lane to the unreachable server should close")
        return
    }
    await #expect(throws: (any Error).self) { _ = try await shared.openLane(to: one.record) }
    #expect(try await roundTrip(b, "still") == "two:still")
    #expect(await relay.connects == 1)
    await shared.close()
}

@Test(.timeLimit(.minutes(1)))
func aServerWithAnotherKeyIsRefused() async throws {
    let one = echoServer("one:")
    let relay = FakeLaneRelay([one])
    let shared = laneConnection(relay)
    var forged = one.record
    forged.signingKey = CloudflareRelayEndpointKey().publicKey.base64URL
    await #expect(throws: AccountError.invalidServerKey) { _ = try await shared.openLane(to: forged) }
    await shared.close()
}

@Test func whatAnAgentCameBackWithoutIsReadAndUnknownCodesAreLeftOut() throws {
    func session(_ fields: String) throws -> AccountSession {
        try JSONDecoder().decode(AccountSession.self, from: Data(#"{"id":"a","running":true\#(fields)}"#.utf8))
    }
    #expect(try session(#","agentNotKept":["permissionMode","gremlins","pluginMissing"]"#).agentLosses
            == [.permissionMode, .pluginMissing])
    #expect(try session("").agentNotKept == nil)
    #expect(try session("").agentLosses.isEmpty)
}

@Test(.timeLimit(.minutes(1)))
func announcedRevisionsArrive() async throws {
    let server = FakeLaneServer(handle: { kind, payload in
        kind == 16 ? [(UInt8(0x89), payload), (UInt8(0xa2), Data([0, 0, 0, 0, 0, 0, 0, 9]))] : []
    })
    let shared = laneConnection(FakeLaneRelay([server]))
    let client = try AccountServerClient(connection: shared, server: server.record,
                                         endpointKey: CloudflareRelayEndpointKey())
    var revisions = client.layoutChanges().makeAsyncIterator()
    #expect(await revisions.next() == 9)
    await shared.close()
}

@Test(.timeLimit(.minutes(1)))
func theBrowserProxyReachesTheServerAndBack() async throws {
    let server = FakeLaneServer(handle: { kind, payload in
        switch kind {
        case 54: [(0xa3, tunnelNumber(payload))]
        case 55: [(0xa4, echoed(payload))]
        default: []
        }
    })
    let shared = laneConnection(FakeLaneRelay([server]))
    let client = try AccountServerClient(connection: shared, server: server.record,
                                         endpointKey: CloudflareRelayEndpointKey())
    let browser = AccountBrowserTunnel(server: client)
    let endpoint = try await browser.start()
    let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .connect(host: "127.0.0.1", port: Int(endpoint.port)) { channel in
            channel.eventLoop.makeCompletedFuture {
                try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
            }
        }
    let credentials = Data("\(endpoint.username):\(endpoint.password)".utf8).base64EncodedString()
    try await channel.executeThenClose { inbound, outbound in
        var reader = inbound.makeAsyncIterator()
        var received = ""
        func read(until suffix: String) async throws {
            while !received.hasSuffix(suffix) {
                let buffer = try #require(try await reader.next())
                received += String(decoding: buffer.readableBytesView, as: UTF8.self)
            }
        }
        try await outbound.write(ByteBuffer(string:
            "CONNECT localhost:80 HTTP/1.1\r\nProxy-Authorization: Basic \(credentials)\r\n\r\n"))
        try await read(until: "\r\n\r\n")
        #expect(received.hasPrefix("HTTP/1.1 200"))
        try await outbound.write(ByteBuffer(string: "ping"))
        try await read(until: "echoServer:ping")
    }
    await browser.stop()
    await shared.close()
}

@Test(.timeLimit(.minutes(1)))
func waitingCiphertextLeavesInFullFrames() async throws {
    let outbox = LaneOutbox()
    let size = RelayTerminalTLS.maximumRecord
    // A full record as TLS writes it, with the bytes it adds, three times over.
    let records = (1...3).map { Data(repeating: UInt8($0), count: size + 22) }
    for record in records { try await outbox.add(record) }
    let frames = await outbox.take(12)
    #expect(frames.map(\.count) == [size, size, size, 66])
    #expect(frames.reduce(Data(), +) == records.reduce(Data(), +))
    await outbox.finish()
    #expect(await outbox.take(12).isEmpty)
}
#endif
