import Foundation

/// A local browser proxy whose far end is a server: the web view points at the returned endpoint
/// and every connection it makes leaves from that server.
public actor AccountBrowserTunnel {
    private struct Stream {
        var tunnel: AccountTunnel?
        var pump: Task<Void, Never>?
        /// nil for a host whose traffic is passed on as it is.
        var rewriter: RemoteHTTPRewriter?
        /// The proxy takes one piece at a time and says when it has written it.
        var acknowledgement: CheckedContinuation<Void, Error>?
    }

    private static let chunk = 32_768
    private let server: AccountServerClient
    private var proxy: RemoteBrowserProxy?
    private var streams: [UUID: Stream] = [:]

    /// Connections to a `RemoteLoopback` name go to the host it stands for, and are made to look
    /// as if they came from the server itself.
    public init(server: AccountServerClient) {
        self.server = server
    }

    public func start(protocolKind: RemoteBrowserProxyProtocol = .httpConnect) async throws
        -> RemoteBrowserProxyEndpoint {
        guard proxy == nil else { throw RemoteError.invalidMessage }
        let proxy = RemoteBrowserProxy(send: { [weak self] parameters in
            guard let self else { throw RemoteError.disconnected }
            try await self.receive(parameters)
        }, limits: .account)
        self.proxy = proxy
        do {
            return try await proxy.start(protocolKind: protocolKind)
        } catch {
            self.proxy = nil
            throw error
        }
    }

    public func stop() async {
        let proxy = proxy
        self.proxy = nil
        await proxy?.stop()
        for id in Array(streams.keys) { await discard(id) }
    }

    private func receive(_ parameters: BrowserTunnelParameters) async throws {
        let id = parameters.streamID
        switch parameters.action {
        case .open:
            guard let host = parameters.host, let port = parameters.port else { throw RemoteError.invalidMessage }
            streams[id] = Stream(rewriter: RemoteHTTPRewriter(host: host))
            streams[id]?.pump = Task { [weak self] in await self?.pump(id, host: host, port: port) }
        case .data:
            guard let tunnel = streams[id]?.tunnel else {
                try await proxy?.receive(.init(streamID: id, action: .close))
                return
            }
            do {
                let bytes = streams[id]?.rewriter?.outbound(parameters.bytes) ?? parameters.bytes
                if !bytes.isEmpty { try await tunnel.send(bytes) }
            } catch {
                await discard(id)
                throw error
            }
            try await proxy?.receive(.init(streamID: id, action: .ack))
        case .ack:
            let waiting = streams[id]?.acknowledgement
            streams[id]?.acknowledgement = nil
            waiting?.resume()
        case .close:
            await discard(id)
        case .opened:
            throw RemoteError.invalidMessage
        }
    }

    private func pump(_ id: UUID, host: String, port: UInt16) async {
        do {
            // The proxy says nothing to the web view until it is opened, so waiting here only
            // makes that connection slower.
            let tunnel = try await open(host: RemoteLoopback.realHost(host) ?? host, port: port)
            guard streams[id] != nil else {
                await tunnel.close()
                return
            }
            streams[id]?.tunnel = tunnel
            try await proxy?.receive(.init(streamID: id, action: .opened))
            for try await received in tunnel.incoming {
                try await pass(id, streams[id]?.rewriter?.inbound(received) ?? received)
            }
            try await pass(id, streams[id]?.rewriter?.remaining() ?? Data())
        } catch {
            // Closing the stream below is how the web view learns of any failure here.
        }
        await finish(id)
    }

    private func pass(_ id: UUID, _ bytes: Data) async throws {
        for start in stride(from: 0, to: bytes.count, by: Self.chunk) {
            try await deliver(id, Data(bytes.dropFirst(start).prefix(Self.chunk)))
        }
    }

    /// A server with no lane free is waited for, not failed.
    private func open(host: String, port: UInt16) async throws -> AccountTunnel {
        while true {
            do {
                return try await server.openTunnel(host: host, port: port)
            } catch AccountError.tooManyConnections, AccountError.refused(AccountWire.capacityRefusal) {
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func finish(_ id: UUID) async {
        guard streams[id] != nil else { return }
        do {
            try await proxy?.receive(.init(streamID: id, action: .close))
        } catch {
            // The proxy has already let go of this stream.
        }
        await discard(id)
    }

    private func deliver(_ id: UUID, _ bytes: Data) async throws {
        guard streams[id] != nil, let proxy else { throw CancellationError() }
        try await withCheckedThrowingContinuation { continuation in
            streams[id]?.acknowledgement = continuation
            Task {
                do {
                    try await proxy.receive(.init(streamID: id, action: .data, bytes: bytes))
                } catch {
                    self.fail(id, error)
                }
            }
        }
    }

    private func fail(_ id: UUID, _ error: Error) {
        let waiting = streams[id]?.acknowledgement
        streams[id]?.acknowledgement = nil
        waiting?.resume(throwing: error)
    }

    private func discard(_ id: UUID) async {
        guard let stream = streams.removeValue(forKey: id) else { return }
        stream.acknowledgement?.resume(throwing: CancellationError())
        stream.pump?.cancel()
        await stream.tunnel?.close()
    }
}
