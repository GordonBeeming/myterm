import CryptoKit
import Darwin
import Foundation
import Network
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import X509

/// A mutually authenticated connection to one Rust session owner. Payloads
/// are the existing terminal protocol bytes, with TLS record framing removed.
public struct RelayTerminalByteChannel: Sendable {
    public let incoming: AsyncThrowingStream<Data, Error>
    private let writer: NIOAsyncChannelOutboundWriter<ByteBuffer>

    private let terminal: Channel

    fileprivate init(incoming: AsyncThrowingStream<Data, Error>,
                     writer: NIOAsyncChannelOutboundWriter<ByteBuffer>, terminal: Channel) {
        self.incoming = incoming
        self.writer = writer
        self.terminal = terminal
    }

    /// Tells the server this side is finished, with TLS's own closing alert. `carry` has to keep
    /// running for the alert to leave.
    func finish() {
        terminal.close(promise: nil)
    }

    public func send(_ bytes: Data) async throws {
        guard !bytes.isEmpty else { throw RemoteError.invalidMessage }
        guard bytes.count <= 65_536 + 5 else { throw RemoteError.messageTooLarge }
        var framed = ByteBuffer()
        for offset in stride(from: 0, to: bytes.count, by: RelayTerminalTLS.maximumRecord) {
            let count = min(RelayTerminalTLS.maximumRecord, bytes.count - offset)
            framed.writeInteger(UInt16(count))
            framed.writeBytes(bytes.dropFirst(offset).prefix(count))
        }
        // One write preserves packet order even when a packet needs several TLS records.
        try await writer.write(framed)
    }
}

enum RelayTerminalTLS {
    static let applicationProtocol = "myterm-relay-terminal/1"
    static let maximumRecord = NativeTerminalWire.maximumRecord

    struct Ciphertext: Sendable {
        let input: NIOAsyncChannelInboundStream<ByteBuffer>
        let output: NIOAsyncChannelOutboundWriter<ByteBuffer>
    }

    static func withConnection<Output: Sendable>(
        clientKey: CloudflareRelayEndpointKey,
        pinnedServerKey: Data,
        receiveOwnerEvents: Bool = false,
        heartbeatInterval: Duration = .seconds(1),
        recordBuffer: Int = 16,
        carry: @escaping @Sendable (Ciphertext) async throws -> Void,
        use: @escaping @Sendable (RelayTerminalByteChannel) async throws -> Output
    ) async throws -> Output {
        guard pinnedServerKey.count == 32, pinnedServerKey != clientKey.publicKey else {
            throw RemoteError.wrongPeer
        }
        let identity = try makeIdentity(clientKey)
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.minimumTLSVersion = .tlsv13
        configuration.maximumTLSVersion = .tlsv13
        configuration.certificateVerification = .noHostnameVerification
        configuration.certificateChain = [.certificate(identity.certificate)]
        configuration.privateKey = .privateKey(identity.key)
        configuration.applicationProtocols = [applicationProtocol]
        configuration.curves = [.x25519]
        configuration.signingSignatureAlgorithms = [.ed25519]
        configuration.verifySignatureAlgorithms = [.ed25519]
        let context = try NIOSSLContext(configuration: configuration)
        let secured = try await makeChannels(context: context, pinnedServerKey: pinnedServerKey)
        return try await secured.terminal.executeThenClose { inbound, outbound in
            try await secured.wire.executeThenClose { rawInput, rawOutput in
                try await withThrowingTaskGroup(of: Output?.self) { group in
                    group.addTask {
                        defer { secured.wire.channel.close(promise: nil) }
                        do {
                            try await carry(Ciphertext(input: rawInput, output: rawOutput))
                        } catch where receiveOwnerEvents && isTransportClose(error) {
                            return nil
                        }
                        if receiveOwnerEvents { return nil }
                        throw RemoteError.disconnected
                    }
                    group.addTask {
                        try await secured.handshake.get()
                        return .some(try await runTerminal(inbound, outbound, terminal: secured.terminal.channel,
                                                           receiveOwnerEvents: receiveOwnerEvents,
                                                           heartbeatInterval: heartbeatInterval,
                                                           recordBuffer: recordBuffer, use: use))
                    }
                    defer {
                        // Finishing either side also wakes a handshake promise whose
                        // channel is waiting for the last authenticated bytes.
                        secured.terminal.channel.close(promise: nil)
                        secured.wire.channel.close(promise: nil)
                        group.cancelAll()
                    }
                    // Closing the wire delivers EOF after ciphertext already written to the pipe.
                    while let result = try await group.next() {
                        if let result { return result }
                    }
                    throw RemoteError.disconnected
                }
            }
        }
    }

    static func isTransportClose(_ error: any Error) -> Bool {
        if let remote = error as? RemoteError {
            switch remote {
            case .disconnected, .offline, .timedOut: return true
            case .server(let status): return (500..<600).contains(status)
            default: return false
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .cancelled, .userCancelledAuthentication, .userAuthenticationRequired,
                 .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .clientCertificateRejected, .clientCertificateRequired:
                return false
            default: return true
            }
        }
        if let network = error as? NWError, case .posix = network { return true }
        return error is POSIXError || error is ChannelError
    }

    private static func runTerminal<Output: Sendable>(
        _ inbound: NIOAsyncChannelInboundStream<ByteBuffer>,
        _ outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>,
        terminal: Channel,
        receiveOwnerEvents: Bool,
        heartbeatInterval: Duration,
        recordBuffer: Int,
        use: @escaping @Sendable (RelayTerminalByteChannel) async throws -> Output
    ) async throws -> Output {
        let (records, writer) = AsyncThrowingStream<Data, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(recordBuffer))
        return try await withThrowingTaskGroup(of: Void.self) { producer in
            producer.addTask {
                do {
                    try await decode(inbound, receiveOwnerEvents: receiveOwnerEvents, into: writer)
                    writer.finish()
                } catch {
                    writer.finish(throwing: error)
                }
            }
            defer {
                writer.finish()
                producer.cancelAll()
            }
            return try await consumeWithHeartbeat(receiveOwnerEvents: receiveOwnerEvents, records: writer,
                                                  heartbeatInterval: heartbeatInterval) {
                var heartbeat = ByteBuffer()
                heartbeat.writeInteger(UInt16(0))
                try await outbound.write(heartbeat)
            } use: {
                try await use(RelayTerminalByteChannel(incoming: records, writer: outbound,
                                                       terminal: terminal))
            }
        }
    }

    static func consumeWithHeartbeat<Output: Sendable>(
        receiveOwnerEvents: Bool,
        records: AsyncThrowingStream<Data, Error>.Continuation,
        heartbeatInterval: Duration = .seconds(1),
        drainGrace: Duration = .seconds(2),
        sendHeartbeat: @escaping @Sendable () async throws -> Void,
        use: @escaping @Sendable () async throws -> Output
    ) async throws -> Output {
        try await withThrowingTaskGroup(of: Output?.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    try await Task.sleep(for: heartbeatInterval)
                    do { try await sendHeartbeat() }
                    catch {
                        guard receiveOwnerEvents else { throw error }
                        // Bound the wait for more records from a half-open peer. Ending the stream
                        // leaves its queued owner notices available to a still-busy consumer.
                        try await Task.sleep(for: drainGrace)
                        records.finish(throwing: error)
                        return nil
                    }
                }
                throw CancellationError()
            }
            group.addTask { .some(try await use()) }
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let result { return result }
            }
            throw RemoteError.disconnected
        }
    }

    private static func decode(
        _ stream: NIOAsyncChannelInboundStream<ByteBuffer>,
        receiveOwnerEvents: Bool,
        into records: AsyncThrowingStream<Data, Error>.Continuation
    ) async throws {
        var pending = ByteBuffer()
        for try await data in stream {
            pending.writeImmutableBuffer(data)
            while let header = pending.getBytes(at: pending.readerIndex, length: 2) {
                let size = try NativeTerminalWire.recordLength(Data(header))
                let total = size + 2
                guard pending.readableBytes >= total else { break }
                pending.moveReaderIndex(forwardBy: 2)
                guard size != 0 else { continue }
                guard let bytes = pending.readBytes(length: size) else { throw RemoteError.invalidMessage }
                switch records.yield(Data(bytes)) {
                case .enqueued: break
                case .dropped: throw receiveOwnerEvents ? RemoteError.terminalOutputBehind : RemoteError.disconnected
                case .terminated: return
                @unknown default: throw RemoteError.invalidMessage
                }
            }
            pending.discardReadBytes()
        }
        guard pending.readableBytes == 0 else { throw RemoteError.invalidMessage }
    }

    private static func makeIdentity(
        _ identity: CloudflareRelayEndpointKey
    ) throws -> (certificate: NIOSSLCertificate, key: NIOSSLPrivateKey) {
        let endpointKey = try Curve25519.Signing.PrivateKey(rawRepresentation: identity.rawRepresentation)
        let certificateKey = Certificate.PrivateKey(endpointKey)
        let subject = try DistinguishedName { CommonName("myterm-relay-terminal.invalid") }
        let now = Date()
        let certificate = try Certificate(
            version: .v3,
            serialNumber: .init(),
            publicKey: certificateKey.publicKey,
            notValidBefore: now.addingTimeInterval(-3600),
            notValidAfter: now.addingTimeInterval(86_400),
            issuer: subject,
            subject: subject,
            signatureAlgorithm: .ed25519,
            extensions: .init(),
            issuerPrivateKey: certificateKey
        )
        let leaf = try NIOSSLCertificate(bytes: certificate.serializeAsPEM().derBytes, format: .der)
        // RFC 8410 PrivateKeyInfo for a 32-byte Ed25519 seed.
        var der: [UInt8] = [0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70,
                            0x04, 0x22, 0x04, 0x20]
        der.append(contentsOf: identity.rawRepresentation)
        defer {
            der.withUnsafeMutableBytes { bytes in
                _ = bytes.initializeMemory(as: UInt8.self, repeating: 0)
            }
        }
        return (leaf, try NIOSSLPrivateKey(bytes: der, format: .der))
    }

    private static func makeChannels(
        context: NIOSSLContext,
        pinnedServerKey: Data
    ) async throws -> (terminal: NIOAsyncChannel<ByteBuffer, ByteBuffer>,
                      wire: NIOAsyncChannel<ByteBuffer, ByteBuffer>,
                      handshake: EventLoopFuture<Void>) {
        let descriptors = try RelaySocketDescriptors()
        let group = MultiThreadedEventLoopGroup.singleton
        let wire: NIOAsyncChannel<ByteBuffer, ByteBuffer> = try await descriptors.open(.wire, group: group) { channel in
            try NIOAsyncChannel(wrappingChannelSynchronously: channel, configuration: .init(
                backPressureStrategy: .init(lowWatermark: 2, highWatermark: 4)))
        }
        do {
            let result: (NIOAsyncChannel<ByteBuffer, ByteBuffer>, EventLoopFuture<Void>) =
                try await descriptors.open(.terminal, group: group) { channel in
                    let ready = channel.eventLoop.makePromise(of: Void.self)
                    let tls = try NIOSSLClientHandler(
                        context: context, serverHostname: nil, customVerificationCallback: { certificates, decision in
                            let matches = certificates.count == 1 && certificates.first.map { certificate in
                                do {
                                    let bytes = try certificate.toDERBytes()
                                    guard bytes.count <= 4096 else { return false }
                                    let parsed = try Certificate(derEncoded: bytes)
                                    return Curve25519.Signing.PublicKey(parsed.publicKey)?.rawRepresentation == pinnedServerKey
                                } catch { return false }
                            } == true
                            decision.succeed(matches ? .certificateVerified : .failed)
                        })
                    try channel.pipeline.syncOperations.addHandler(tls)
                    try channel.pipeline.syncOperations.addHandler(RelayTLSHandshake(ready))
                    let terminal = try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel,
                        configuration: .init(backPressureStrategy: .init(lowWatermark: 2, highWatermark: 4)))
                    return (terminal, ready.futureResult)
                }
            return (result.0, wire, result.1)
        } catch {
            wire.channel.close(promise: nil)
            throw error
        }
    }
}

private final class RelayTLSHandshake: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private var ready: EventLoopPromise<Void>?
    private var deadline: Scheduled<Void>?

    init(_ ready: EventLoopPromise<Void>) { self.ready = ready }

    func handlerAdded(context: ChannelHandlerContext) {
        let channel = context.channel
        deadline = context.eventLoop.scheduleTask(in: .seconds(12)) { channel.close(promise: nil) }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let tls = event as? TLSUserEvent, case .handshakeCompleted(let negotiated) = tls {
            if negotiated == RelayTerminalTLS.applicationProtocol {
                complete(.success(()))
            } else {
                complete(.failure(RemoteError.unsupportedVersion))
                context.close(promise: nil)
            }
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        complete(.failure(RemoteError.disconnected))
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        complete(.failure(error))
        context.fireErrorCaught(error)
    }

    private func complete(_ result: Result<Void, Error>) {
        deadline?.cancel()
        deadline = nil
        ready?.completeWith(result)
        ready = nil
    }
}

/// A bounded in-process stream feeding the real NIO pipe channels. One end
/// terminates TLS and the other is owned exclusively by the ciphertext pump.
private final class RelaySocketDescriptors {
    enum Side { case terminal, wire }
    private var terminal: (input: CInt, output: CInt)
    private var wire: (input: CInt, output: CInt)

    init() throws {
        var pair = [CInt](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let firstOutput = dup(pair[0])
        let secondOutput = dup(pair[1])
        let descriptors = pair + [firstOutput, secondOutput]
        do {
            guard firstOutput >= 0, secondOutput >= 0 else { throw POSIXError(.EMFILE) }
            for descriptor in descriptors {
                var enabled: CInt = 1
                guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) != -1,
                      setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled,
                                 socklen_t(MemoryLayout<CInt>.size)) == 0 else {
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
            }
            terminal = (pair[0], firstOutput)
            wire = (pair[1], secondOutput)
        } catch {
            for descriptor in descriptors where descriptor >= 0 { _ = close(descriptor) }
            throw error
        }
    }

    func open<Output: Sendable>(
        _ side: Side,
        group: MultiThreadedEventLoopGroup,
        initialize: @escaping @Sendable (Channel) throws -> Output
    ) async throws -> Output {
        let descriptors = side == .terminal ? terminal : wire
        let result = try await NIOPipeBootstrap(group: group).takingOwnershipOfDescriptors(
            input: descriptors.input, output: descriptors.output
        ) { channel in
            channel.eventLoop.makeCompletedFuture { try initialize(channel) }
        }
        switch side {
        case .terminal: terminal = (-1, -1)
        case .wire: wire = (-1, -1)
        }
        return result
    }

    deinit {
        for descriptor in [terminal.input, terminal.output, wire.input, wire.output] where descriptor >= 0 {
            _ = close(descriptor)
        }
    }
}
