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

/// The server end of one lane: real TLS over an in-memory channel, then the server's own framing.
actor FakeLane {
    typealias Handler = @Sendable (UInt8, Data) -> [(UInt8, Data)]
    private let channel: NIOAsyncTestingChannel
    private let handle: Handler
    private var pending = Data()
    private var splitter = RelayFrameSplitter()

    init(key: CloudflareRelayEndpointKey, handle: @escaping Handler) async throws {
        let signing = try Curve25519.Signing.PrivateKey(rawRepresentation: key.rawRepresentation)
        let private_ = Certificate.PrivateKey(signing)
        let name = try DistinguishedName { CommonName("server.invalid") }
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: private_.publicKey,
            notValidBefore: Date().addingTimeInterval(-60), notValidAfter: Date().addingTimeInterval(3_600),
            issuer: name, subject: name, signatureAlgorithm: .ed25519, extensions: .init(),
            issuerPrivateKey: private_)
        var der: [UInt8] = [0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70,
                            0x04, 0x22, 0x04, 0x20]
        der.append(contentsOf: key.rawRepresentation)
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(try NIOSSLCertificate(
                bytes: certificate.serializeAsPEM().derBytes, format: .der))],
            privateKey: .privateKey(try NIOSSLPrivateKey(bytes: der, format: .der)))
        configuration.minimumTLSVersion = .tlsv13
        configuration.applicationProtocols = [RelayTerminalTLS.applicationProtocol]
        configuration.signingSignatureAlgorithms = [.ed25519]
        let context = try NIOSSLContext(configuration: configuration)
        channel = NIOAsyncTestingChannel()
        try await channel.pipeline.addHandler(NIOSSLServerHandler(context: context)).get()
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).get()
        self.handle = handle
    }

    /// True once the client's closing alert has arrived.
    var isClosed: Bool { !channel.isActive }

    /// Returns the ciphertext to send back.
    func receive(_ ciphertext: Data) async throws -> [Data] {
        try await channel.writeInbound(ByteBuffer(bytes: ciphertext))
        while let buffer: ByteBuffer = try await channel.readInbound() {
            pending.append(contentsOf: buffer.readableBytesView)
        }
        while pending.count >= 2 {
            let size = Int(pending[pending.startIndex]) << 8 | Int(pending[pending.startIndex + 1])
            guard pending.count >= size + 2 else { break }
            let record = Data(pending.dropFirst(2).prefix(size))
            pending = Data(pending.dropFirst(size + 2))
            for frame in try splitter.append(record) {
                for reply in handle(frame[frame.startIndex], Data(frame.dropFirst(5))) {
                    try await write(NativeTerminalWire.frame(reply.0, payload: reply.1))
                }
            }
        }
        var out: [Data] = []
        while let buffer: ByteBuffer = try await channel.readOutbound() {
            out.append(Data(buffer.readableBytesView))
        }
        return out
    }

    private func write(_ frame: Data) async throws {
        for start in stride(from: 0, to: frame.count, by: RelayTerminalTLS.maximumRecord) {
            let chunk = frame.dropFirst(start).prefix(RelayTerminalTLS.maximumRecord)
            var buffer = ByteBuffer()
            buffer.writeInteger(UInt16(chunk.count))
            buffer.writeBytes(chunk)
            try await channel.writeOutbound(buffer)
        }
    }
}

struct FakeLaneServer: Sendable {
    let key = CloudflareRelayEndpointKey()
    let handle: FakeLane.Handler
    var record: AccountLayout.Server {
        .init(id: key.endpointID, name: "s", platform: "linux", signingKey: key.publicKey.base64URL)
    }
}

/// The relay: routes each lane's frames to its server by destination and generation.
actor FakeLaneRelay: AccountRelaySocket {
    private let servers: [String: FakeLaneServer]
    private var offline: Set<String> = []
    private var lanes: [Data: FakeLane] = [:]
    private var events: AsyncThrowingStream<CloudflareRelayEvent, Error>.Continuation?
    private(set) var connects = 0
    /// Lanes the client has closed with TLS's alert, which is when a server frees them.
    private(set) var closedByClient = 0
    private var closed: Set<Data> = []
    /// The next number each lane's server will take, and what it has dropped for having another.
    private var expected: [Data: UInt32] = [:]
    private(set) var numbered = 0
    /// How much of the stream each numbered frame carried.
    private(set) var numberedSizes: [Int] = []

    /// Frames are taken and never answered, as a server that has hung does.
    private var silent = false

    func setSilent(_ value: Bool) { silent = value }

    /// Run as each numbered frame arrives, so that a test can make the link a far one.
    private let slowLink: (@Sendable () async throws -> Void)?

    init(_ servers: [FakeLaneServer], slowLink: (@Sendable () async throws -> Void)? = nil) {
        self.slowLink = slowLink
        self.servers = Dictionary(uniqueKeysWithValues: servers.map { ($0.key.endpointID, $0) })
    }

    func connect() async throws -> AsyncThrowingStream<CloudflareRelayEvent, Error> {
        connects += 1
        let (stream, continuation) = AsyncThrowingStream<CloudflareRelayEvent, Error>.makeStream()
        events = continuation
        continuation.yield(.ready)
        return stream
    }

    func send(destination: String, ciphertext: Data) async throws {
        guard let server = servers[destination], !offline.contains(destination) else {
            events?.yield(.unavailable(endpointID: destination))
            throw RemoteError.disconnected
        }
        if silent { return }
        let generation = Data(ciphertext.dropFirst().prefix(16))
        if ciphertext.first == 1 { lanes[generation] = try await FakeLane(key: server.key, handle: server.handle) }
        guard let lane = lanes[generation] else {
            events?.yield(.frame(.init(sender: destination, receipt: UUID().uuidString,
                                       ciphertext: Data([0]) + generation)))
            return
        }
        var payload = Data(ciphertext.dropFirst(17))
        if ciphertext.first == 2 {
            let number = payload.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            // As the server does: anything but the next one is dropped, and still acknowledged.
            guard number == expected[generation, default: 0] else { return }
            expected[generation] = number + 1
            numbered += 1
            payload = Data(payload.dropFirst(4))
            numberedSizes.append(payload.count)
            try await slowLink?()
        }
        let replies = try await lane.receive(payload)
        if await lane.isClosed, closed.insert(generation).inserted { closedByClient += 1 }
        for reply in replies {
            // The server never puts more than one record's worth in a frame.
            for start in stride(from: 0, to: reply.count, by: RelayTerminalTLS.maximumRecord) {
                let chunk = reply.dropFirst(start).prefix(RelayTerminalTLS.maximumRecord)
                events?.yield(.frame(.init(sender: destination, receipt: UUID().uuidString,
                                           ciphertext: Data([0]) + generation + chunk)))
            }
        }
    }

    func acknowledge(_ receipt: String) async throws {}
    func disconnect() async { events?.finish() }
    func drop() {
        lanes.removeAll()
        events?.finish(throwing: RemoteError.disconnected)
    }
    /// The server is restarted: the relay socket stays, and the new one knows none of its lanes.
    func forgetLanes() { lanes.removeAll() }
    func takeOffline(_ server: FakeLaneServer) { offline.insert(server.key.endpointID) }
}

func laneConnection(_ relay: FakeLaneRelay, readyTimeout: Duration = .seconds(5)) -> AccountRelayConnection {
    AccountRelayConnection(endpointKey: CloudflareRelayEndpointKey(),
                           makeSocket: { (relay, {}) }, reconnectDelay: { _ in .milliseconds(10) },
                           readyTimeout: readyTimeout)
}

/// Echoes each frame back with its server's name in front.
func echoServer(_ name: String) -> FakeLaneServer {
    FakeLaneServer(handle: { kind, payload in [(kind, Data(name.utf8) + payload)] })
}

func roundTrip(_ frames: AccountFrames, _ text: String) async throws -> String {
    try await frames.send(99, Data(text.utf8))
    return String(decoding: try await frames.reply(99), as: UTF8.self)
}

/// The number of the laneConnection a `TUNNEL_OPEN` asks for, as the replies carry it.
func tunnelNumber(_ payload: Data) -> Data {
    struct Target: Decodable { let stream: UInt32 }
    var number = ((try? JSONDecoder().decode(Target.self, from: payload))?.stream ?? 0).bigEndian
    return withUnsafeBytes(of: &number) { Data($0) }
}

func echoed(_ payload: Data) -> Data {
    Data(payload.prefix(4)) + Data("echoServer:".utf8) + payload.dropFirst(4)
}
#endif
