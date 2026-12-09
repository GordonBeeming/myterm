import CryptoKit
import Darwin
import Foundation
import Network
import os

/// One tab's local access. Listens on 127.0.0.1 and forwards each accepted connection to the same
/// port on the pane's own host (the loopback addresses for `localhost`, or exactly the IP literal),
/// rewriting both directions through `LoopbackHTTPRewriter`.
/// The only host it serves is `<label>.<suffix>`, fixed when the forwarder is created from the tab
/// and the pane's host, so another tab's or host's virtual name can't borrow this access and a
/// restarted phone proxy needs no re-registering.
actor CompanionLoopbackForwarder {
    static let hostSuffix = "myterm-loopback.invalid"
    static let localHostSuffix = "myterm-local.invalid"
    enum ForwarderError: Error { case forbidden, tooManyListeners }

    static func isVirtualHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower.hasSuffix("." + hostSuffix) || lower.hasSuffix("." + localHostSuffix)
    }

    /// `<first 32 hex of SHA-256("<scope id lowercased>|<canonical host>")>.<suffix>`. The Companion
    /// computes the same name, so it is stable across reconnects yet differs per scope (the tab's browser profile store, else the tab) and per host,
    /// which keeps cookies and storage from being shared between hosts.
    static func virtualHost(scopeID: UUID, anchor: NativeBrowserDestinationPolicy.LocalAnchor) -> String? {
        guard let host = anchor.host else { return nil }
        let digest = SHA256.hash(data: Data("\(scopeID.uuidString.lowercased())|\(host)".utf8))
        let label = digest.map { String(format: "%02x", $0) }.joined().prefix(32)
        return "\(label).\(anchor.isLoopback ? hostSuffix : localHostSuffix)"
    }

    /// The forwarder a tunnel with this anchor gets, or nil when the anchor grants no local access.
    static func make(anchor: NativeBrowserDestinationPolicy.LocalAnchor, scopeID: UUID, routeLabel: String) -> CompanionLoopbackForwarder? {
        guard let virtualHost = virtualHost(scopeID: scopeID, anchor: anchor), let authorityHost = anchor.authorityHost else { return nil }
        let candidates: [String]
        switch anchor {
        case .none: return nil
        case .loopbackName: candidates = ["127.0.0.1", "::1"]
        case .literal(_, let address):
            let text = NativeBrowserDestinationPolicy.numericText(address)
            guard !text.isEmpty else { return nil }
            candidates = [text]
        }
        var namedHost = false
        if case .loopbackName = anchor { namedHost = true }
        return CompanionLoopbackForwarder(routeLabel: routeLabel, virtualHost: virtualHost, candidates: candidates,
                                          authorityHost: authorityHost, keepsCookieDomain: namedHost)
    }

    private static let maxListeners = 16
    private static let maxConnections = 32

    private let routeLabel: String
    private let candidates: [String]
    nonisolated let authorityHost: String
    private let keepsCookieDomain: Bool
    private let idleGrace: Duration
    private let listenerFactory: @Sendable (NWParameters) async throws -> NWListener
    private let virtualHost: String
    private var listeners: [UInt16: (listener: NWListener, localPort: UInt16, lastUsed: ContinuousClock.Instant)] = [:]
    private var starting: [UInt16: Task<UInt16, Error>] = [:]
    private var connections: [UUID: (connection: LoopbackConnection, port: UInt16)] = [:]
    private var closed = false

    /// `idleGrace` keeps a just-handed-out listener alive long enough for the tunnel to connect to it.
    init(routeLabel: String, virtualHost: String, candidates: [String], authorityHost: String,
         keepsCookieDomain: Bool = false, idleGrace: Duration = .seconds(10),
         listenerFactory: @escaping @Sendable (NWParameters) async throws -> NWListener = { try NWListener(using: $0) }) {
        self.routeLabel = routeLabel
        self.virtualHost = virtualHost.lowercased()
        self.candidates = candidates
        self.authorityHost = authorityHost
        self.keepsCookieDomain = keepsCookieDomain
        self.idleGrace = idleGrace
        self.listenerFactory = listenerFactory
    }

    /// Strict equality: anything but this tab's own name is refused.
    func registerVirtualHost(_ host: String) throws {
        guard !closed, host.lowercased() == virtualHost else { throw ForwarderError.forbidden }
    }

    /// The local endpoint that forwards to `port` on the pane's host.
    func endpoint(port: UInt16) async throws -> (String, UInt16) {
        guard !closed, port > 0 else { throw ForwarderError.forbidden }
        if let existing = listeners[port] {
            listeners[port]?.lastUsed = .now
            return ("127.0.0.1", existing.localPort)
        }
        let task: Task<UInt16, Error>
        if let pending = starting[port] { task = pending }
        else {
            if listeners.count + starting.count >= Self.maxListeners { retireIdleListeners() }
            guard listeners.count + starting.count < Self.maxListeners else { throw ForwarderError.tooManyListeners }
            task = Task { try await self.startListener(targetPort: port) }
            starting[port] = task
        }
        do {
            let local = try await task.value
            guard !closed else { throw CancellationError() }
            return ("127.0.0.1", local)
        } catch {
            // A newer attempt may already hold this slot; only release our own reservation.
            if starting[port] == task { starting[port] = nil }
            throw error
        }
    }

    /// Frees slots held by listeners nothing is using, so the bound counts ports in use rather than
    /// every port ever visited.
    private func retireIdleListeners() {
        let active = Set(connections.values.map(\.port))
        let now = ContinuousClock.now
        for (port, entry) in listeners where !active.contains(port) && now - entry.lastUsed >= idleGrace {
            entry.listener.cancel()
            listeners[port] = nil
        }
    }

    private func startListener(targetPort: UInt16) async throws -> UInt16 {
        guard !closed else { throw CancellationError() }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try await listenerFactory(parameters)
        guard !closed else { listener.cancel(); throw CancellationError() }
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection, targetPort: targetPort) }
        }
        let localPort: UInt16
        do {
            localPort = try await withCheckedThrowingContinuation { continuation in
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        listener.stateUpdateHandler = nil
                        guard let port = listener.port?.rawValue else {
                            continuation.resume(throwing: ForwarderError.forbidden)
                            return
                        }
                        continuation.resume(returning: port)
                    case .failed(let error):
                        listener.stateUpdateHandler = nil
                        continuation.resume(throwing: error)
                    case .cancelled:
                        listener.stateUpdateHandler = nil
                        continuation.resume(throwing: CancellationError())
                    default: break
                    }
                }
                listener.start(queue: .global(qos: .userInitiated))
            }
        } catch {
            listener.cancel()
            throw error
        }
        guard !closed else { listener.cancel(); throw CancellationError() }
        listeners[targetPort] = (listener, localPort, .now)
        starting[targetPort] = nil
        return localPort
    }

    private func accept(_ connection: NWConnection, targetPort: UInt16) {
        guard !closed, connections.count < Self.maxConnections else {
            connection.cancel()
            return
        }
        let id = UUID()
        let pair = LoopbackConnection(
            client: connection,
            rewriter: LoopbackHTTPRewriter(virtualHost: virtualHost, authorityHost: authorityHost, port: targetPort,
                                        keepsCookieDomain: keepsCookieDomain),
            candidates: candidates,
            targetPort: targetPort,
            routeLabel: routeLabel,
            onClose: { [weak self] in Task { await self?.forget(id) } })
        connections[id] = (pair, targetPort)
        listeners[targetPort]?.lastUsed = .now
        pair.start()
    }

    private func forget(_ id: UUID) {
        if let port = connections.removeValue(forKey: id)?.port { listeners[port]?.lastUsed = .now }
    }

    func close() {
        closed = true
        for task in starting.values { task.cancel() }
        starting.removeAll()
        for entry in listeners.values { entry.listener.cancel() }
        listeners.removeAll()
        for entry in connections.values { entry.connection.cancel() }
        connections.removeAll()
    }
}

/// Every callback runs on `queue`, so the rewriter and flags need no further locking.
private final class LoopbackConnection: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "companion-loopback")

    private let queue = DispatchQueue(label: "com.gordonbeeming.myterm.loopback-forwarder.connection")
    private let client: NWConnection
    private var upstream: NWConnection?
    private var rewriter: LoopbackHTTPRewriter
    private let targetPort: UInt16
    private let routeLabel: String
    private let onClose: @Sendable () -> Void
    private var candidates: [NWEndpoint.Host]
    private var closed = false
    private var clientEnded = false
    private var upstreamEnded = false

    init(client: NWConnection, rewriter: LoopbackHTTPRewriter, candidates: [String], targetPort: UInt16,
         routeLabel: String, onClose: @escaping @Sendable () -> Void) {
        self.client = client
        self.rewriter = rewriter
        self.candidates = candidates.map { NWEndpoint.Host($0) }
        self.targetPort = targetPort
        self.routeLabel = routeLabel
        self.onClose = onClose
    }

    func start() { queue.async { self.connectUpstream() } }
    func cancel() { queue.async { self.close() } }

    private func connectUpstream() {
        guard !closed else { return }
        guard let port = NWEndpoint.Port(rawValue: targetPort), !candidates.isEmpty else {
            fail("local destination refused the connection")
            return
        }
        let connection = NWConnection(host: candidates.removeFirst(), port: port, using: .tcp)
        upstream = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection, self.upstream === connection else { return }
            switch state {
            case .ready:
                self.upstreamReady(connection)
            case .failed, .waiting:
                // A refused loopback connect parks in .waiting rather than failing, so both mean
                // "try the other address family".
                connection.stateUpdateHandler = nil
                connection.cancel()
                self.upstream = nil
                self.connectUpstream()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func upstreamReady(_ connection: NWConnection) {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        client.start(queue: queue)
        readClient(upstream: connection)
        readUpstream(connection)
    }

    private func readClient(upstream: NWConnection) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1_024) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            guard error == nil else { self.close(); return }
            var output = Data()
            if let data, !data.isEmpty {
                do { output = try self.rewriter.rewriteClientBytes(data) }
                catch {
                    self.fail("request head rejected: \(error)")
                    return
                }
            }
            if complete { self.clientEnded = true }
            self.forward(output, to: upstream, endOfStream: complete) {
                if complete { self.closeIfBothEnded() } else { self.readClient(upstream: upstream) }
            }
        }
    }

    private func readUpstream(_ upstream: NWConnection) {
        upstream.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1_024) { [weak self] data, _, complete, error in
            guard let self, !self.closed else { return }
            guard error == nil else { self.close(); return }
            var output = Data()
            if let data, !data.isEmpty {
                do {
                    let result = try self.rewriter.rewriteServerBytes(data)
                    output = result.toClient
                    if !result.toUpstream.isEmpty {
                        upstream.send(content: result.toUpstream, completion: .contentProcessed { [weak self] error in
                            if error != nil { self?.close() }
                        })
                    }
                } catch {
                    self.fail("response rejected: \(error)")
                    return
                }
            }
            if complete { self.upstreamEnded = true }
            self.forward(output, to: self.client, endOfStream: complete) {
                if complete { self.closeIfBothEnded() } else { self.readUpstream(upstream) }
            }
        }
    }

    private func forward(_ data: Data, to connection: NWConnection, endOfStream: Bool, then next: @escaping @Sendable () -> Void) {
        if data.isEmpty && !endOfStream { next(); return }
        connection.send(content: data.isEmpty ? nil : data,
                        contentContext: endOfStream ? .finalMessage : .defaultMessage,
                        isComplete: endOfStream,
                        completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if error != nil { self.close() } else { next() }
        })
    }

    private func closeIfBothEnded() {
        if clientEnded && upstreamEnded { close() }
    }

    /// Never logs headers or bodies: they carry cookies and tokens.
    private func fail(_ reason: String) {
        Self.logger.error("Loopback forwarder failed route=\(self.routeLabel, privacy: .public) port=\(self.targetPort, privacy: .public) reason=\(reason, privacy: .public)")
        close()
    }

    private func close() {
        guard !closed else { return }
        closed = true
        upstream?.cancel()
        client.cancel()
        onClose()
    }
}
