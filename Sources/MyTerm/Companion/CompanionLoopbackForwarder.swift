import Darwin
import Foundation
import Network
import os

/// Rewrites the request heads of one HTTP/1.1 client stream so a dev server on the Mac's loopback
/// sees the origin it expects. The phone addresses it as `<uuid>.myterm-loopback.invalid` because
/// WebKit never proxies a literal `localhost`; host checks in dev servers (Vite `allowedHosts`,
/// Rails host authorization) would otherwise refuse that name.
///
/// Pure bytes-in, bytes-out state with no sockets, so framing and limits are unit-testable.
struct LoopbackHTTPRewriter {
    enum Failure: Error, Equatable { case headTooLarge, malformedHead, malformedBody }

    static let maxHeadBytes = 64 * 1_024
    /// A chunk-size line or one trailer line is never legitimately longer than this.
    private static let maxLineBytes = 4_096
    private static let maxStatusLineBytes = 1_024

    private enum State {
        case head
        case body(remaining: Int)
        case chunkSize
        /// Counts the CRLF that follows every chunk's data.
        case chunkData(remaining: Int)
        case trailer
        /// The request carried `Upgrade`; the server's status line decides what follows.
        case upgradePending
        case passthrough
    }

    private var state = State.head
    private var buffer = Data()
    private var trailerBytes = 0
    private var statusBuffer = Data()
    private let virtualHost: String
    private let authorityHost: String
    private let port: UInt16

    /// `authorityHost` is what the dev server should see: `localhost` for loopback, the pane's own
    /// host (IPv6 literals already bracketed) for an address-anchored tab.
    init(virtualHost: String, authorityHost: String = "localhost", port: UInt16) {
        self.virtualHost = virtualHost.lowercased()
        self.authorityHost = authorityHost
        self.port = port
    }

    var isPassthrough: Bool {
        if case .passthrough = state { return true }
        return false
    }

    private var authority: String { port == 80 ? authorityHost : "\(authorityHost):\(port)" }

    /// Returns the bytes to forward upstream. Throws when the stream must be closed.
    mutating func rewriteClientBytes(_ input: Data) throws -> Data {
        var output = Data()
        var pending = input
        while !pending.isEmpty {
            switch state {
            case .passthrough, .upgradePending:
                // Nothing is sent before an upgrade answer except the upgraded protocol itself.
                output.append(pending)
                pending = Data()
            case .head:
                let searchStart = max(0, buffer.count - 3)
                buffer.append(pending)
                pending = Data()
                guard let end = buffer.range(of: Data("\r\n\r\n".utf8), in: searchStart..<buffer.count) else {
                    guard buffer.count <= Self.maxHeadBytes else { throw Failure.headTooLarge }
                    continue
                }
                guard end.upperBound <= Self.maxHeadBytes else { throw Failure.headTooLarge }
                let head = Data(buffer.prefix(end.upperBound))
                pending = Data(buffer.suffix(from: end.upperBound))
                buffer = Data()
                output.append(try rewriteHead(head))
            case .body(let remaining):
                let taken = min(remaining, pending.count)
                output.append(pending.prefix(taken))
                pending.removeFirst(taken)
                state = remaining == taken ? .head : .body(remaining: remaining - taken)
            case .chunkData(let remaining):
                let taken = min(remaining, pending.count)
                output.append(pending.prefix(taken))
                pending.removeFirst(taken)
                state = remaining == taken ? .chunkSize : .chunkData(remaining: remaining - taken)
            case .chunkSize:
                guard let line = try takeLine(from: &pending, into: &output, limit: Self.maxLineBytes) else { continue }
                state = try Self.chunkState(forSizeLine: line)
                trailerBytes = 0
            case .trailer:
                guard let line = try takeLine(from: &pending, into: &output, limit: Self.maxLineBytes) else { continue }
                trailerBytes += line.count
                guard trailerBytes <= Self.maxHeadBytes else { throw Failure.headTooLarge }
                if line == Data("\r\n".utf8) { state = .head }
            }
        }
        return output
    }

    /// Watches only the status line of the server's first answer to an `Upgrade` request.
    mutating func serverBytes(_ input: Data) throws {
        guard case .upgradePending = state else { return }
        statusBuffer.append(input)
        guard let newline = statusBuffer.firstIndex(of: 0x0A) else {
            guard statusBuffer.count <= Self.maxStatusLineBytes else { throw Failure.malformedHead }
            return
        }
        guard newline < Self.maxStatusLineBytes else { throw Failure.malformedHead }
        let line = String(decoding: statusBuffer.prefix(upTo: newline), as: UTF8.self)
        statusBuffer = Data()
        let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        state = fields.count >= 2 && fields[1] == "101" ? .passthrough : .head
    }

    /// Accumulates one line (through LF) into `buffer`, forwarding every byte verbatim.
    /// Returns the full line once its LF has been seen.
    private mutating func takeLine(from pending: inout Data, into output: inout Data, limit: Int) throws -> Data? {
        if let lineFeed = pending.firstIndex(of: 0x0A) {
            let consumed = pending.distance(from: pending.startIndex, to: lineFeed) + 1
            buffer.append(pending.prefix(consumed))
            output.append(pending.prefix(consumed))
            pending.removeFirst(consumed)
            guard buffer.count <= limit else { throw Failure.malformedBody }
            defer { buffer = Data() }
            return buffer
        }
        buffer.append(pending)
        output.append(pending)
        pending = Data()
        guard buffer.count <= limit else { throw Failure.malformedBody }
        return nil
    }

    private static func chunkState(forSizeLine line: Data) throws -> State {
        guard line.count >= 2, line.suffix(2) == Data("\r\n".utf8) else { throw Failure.malformedBody }
        let text = String(decoding: line.dropLast(2), as: UTF8.self)
        let sizeText = text.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
            .trimmingCharacters(in: .whitespaces)
        guard !sizeText.isEmpty, sizeText.utf8.count <= 15, let size = Int(sizeText, radix: 16), size >= 0 else {
            throw Failure.malformedBody
        }
        return size == 0 ? .trailer : .chunkData(remaining: size + 2)
    }

    private mutating func rewriteHead(_ head: Data) throws -> Data {
        guard let text = String(data: head, encoding: .isoLatin1) else { throw Failure.malformedHead }
        var lines = text.components(separatedBy: "\r\n")
        guard lines.count >= 3, lines.removeLast().isEmpty, lines.removeLast().isEmpty else { throw Failure.malformedHead }
        // A bare CR or LF inside a line is how request smuggling hides a second request.
        guard !lines.contains(where: { $0.contains("\n") || $0.contains("\r") }) else { throw Failure.malformedHead }
        let requestLine = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, !requestLine[0].isEmpty, !requestLine[1].isEmpty,
              requestLine[2].hasPrefix("HTTP/1.") else { throw Failure.malformedHead }

        var contentLength: Int?
        var chunked = false
        var upgrade = false
        for index in 1..<lines.count {
            let line = lines[index]
            guard let first = line.first, first != " ", first != "\t",
                  let colon = line.firstIndex(of: ":") else { throw Failure.malformedHead }
            let name = String(line[..<colon])
            guard !name.isEmpty, !name.contains(" "), !name.contains("\t") else { throw Failure.malformedHead }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch name.lowercased() {
            case "host":
                lines[index] = "\(name): \(authority)"
            case "origin", "referer":
                if let rewritten = rewriteOrigin(value) { lines[index] = "\(name): \(rewritten)" }
            case "content-length":
                guard !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                      let length = Int(value) else { throw Failure.malformedHead }
                if let contentLength, contentLength != length { throw Failure.malformedHead }
                contentLength = length
            case "transfer-encoding":
                let codings = value.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard codings.last == "chunked" else { throw Failure.malformedHead }
                chunked = true
            case "upgrade":
                upgrade = true
            default:
                break
            }
        }
        guard !(chunked && contentLength != nil) else { throw Failure.malformedHead }
        if upgrade { state = .upgradePending }
        else if chunked { state = .chunkSize }
        else if let contentLength, contentLength > 0 { state = .body(remaining: contentLength) }
        else { state = .head }
        guard let rewritten = (lines.joined(separator: "\r\n") + "\r\n\r\n").data(using: .isoLatin1) else {
            throw Failure.malformedHead
        }
        return rewritten
    }

    /// `http://<virtual host>[:port]/path` becomes `http://<authority host>[:port]/path`. The port is kept
    /// as sent so a cross-port request still looks cross-origin to the dev server's CORS check.
    private func rewriteOrigin(_ value: String) -> String? {
        let scheme = "http://"
        guard value.lowercased().hasPrefix(scheme) else { return nil }
        let rest = value.dropFirst(scheme.count)
        let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
        let originAuthority = rest[..<end].lowercased()
        let hostPart: String
        var portPart = ""
        if let colon = originAuthority.lastIndex(of: ":") {
            hostPart = String(originAuthority[..<colon])
            portPart = String(originAuthority[colon...])
            guard portPart.count > 1, portPart.dropFirst().utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        } else {
            hostPart = originAuthority
        }
        guard hostPart == virtualHost else { return nil }
        return scheme + authorityHost + portPart + rest[end...]
    }
}

/// One tab's loopback access. Listens on 127.0.0.1 and forwards each accepted connection to the
/// same port on the Mac's own loopback, rewriting request heads (see `LoopbackHTTPRewriter`).
/// The only host it serves is `<tab id>.<suffix>`, fixed when the forwarder is created, so another
/// tab's virtual host can't borrow this tab's access and a restarted phone proxy needs no re-registering.
actor CompanionLoopbackForwarder {
    static let hostSuffix = "myterm-loopback.invalid"
    static let localHostSuffix = "myterm-local.invalid"
    enum ForwarderError: Error { case forbidden, tooManyListeners }

    /// Where a forwarder connects onward. Each target owns one virtual-host suffix, so a name for
    /// the other kind of tunnel is refused.
    enum Target: Sendable, Equatable {
        case loopback
        /// The `.address` anchor's pinned numeric addresses, tried in order.
        case addresses([String])

        var suffix: String {
            switch self {
            case .loopback: return CompanionLoopbackForwarder.hostSuffix
            case .addresses: return CompanionLoopbackForwarder.localHostSuffix
            }
        }

        var candidates: [String] {
            switch self {
            case .loopback: return ["127.0.0.1", "::1"]
            case .addresses(let addresses): return addresses
            }
        }
    }

    static func isVirtualHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        return lower.hasSuffix("." + hostSuffix) || lower.hasSuffix("." + localHostSuffix)
    }

    /// The forwarder a tunnel with this anchor gets, or nil when the anchor grants no local access.
    static func make(anchor: NativeBrowserDestinationPolicy.LocalAnchor, url: URL, tabID: UUID, routeLabel: String) -> CompanionLoopbackForwarder? {
        switch anchor {
        case .none:
            return nil
        case .loopback:
            return CompanionLoopbackForwarder(routeLabel: routeLabel, tabID: tabID, target: .loopback, authorityHost: "localhost")
        case .address(let pinned):
            guard var host = url.host?.lowercased(), !host.isEmpty else { return nil }
            if host.hasPrefix("[") { host = String(host.dropFirst().dropLast()) }
            let addresses = NativeBrowserDestinationPolicy.addressTexts(pinned)
            guard !addresses.isEmpty else { return nil }
            let authority = host.contains(":") ? "[\(host)]" : host
            return CompanionLoopbackForwarder(routeLabel: routeLabel, tabID: tabID, target: .addresses(addresses), authorityHost: authority)
        }
    }

    private static let maxListeners = 16
    private static let maxConnections = 32

    private let routeLabel: String
    private let target: Target
    private let authorityHost: String
    private let listenerFactory: @Sendable (NWParameters) async throws -> NWListener
    private let virtualHost: String
    private var listeners: [UInt16: (listener: NWListener, localPort: UInt16)] = [:]
    private var starting: [UInt16: Task<UInt16, Error>] = [:]
    private var connections: [UUID: LoopbackConnection] = [:]
    private var closed = false

    init(routeLabel: String, tabID: UUID, target: Target = .loopback, authorityHost: String = "localhost",
         listenerFactory: @escaping @Sendable (NWParameters) async throws -> NWListener = { try NWListener(using: $0) }) {
        self.routeLabel = routeLabel
        self.target = target
        self.virtualHost = tabID.uuidString.lowercased() + "." + target.suffix
        self.authorityHost = authorityHost
        self.listenerFactory = listenerFactory
    }

    /// Strict equality: anything but this tab's own name is refused.
    func registerVirtualHost(_ host: String) throws {
        guard !closed, host.lowercased() == virtualHost else { throw ForwarderError.forbidden }
    }

    /// The local endpoint that forwards to `port` on the Mac's loopback.
    func endpoint(port: UInt16) async throws -> (String, UInt16) {
        guard !closed, port > 0 else { throw ForwarderError.forbidden }
        if let existing = listeners[port] { return ("127.0.0.1", existing.localPort) }
        let task: Task<UInt16, Error>
        if let pending = starting[port] { task = pending }
        else {
            guard listeners.count + starting.count < Self.maxListeners else { throw ForwarderError.tooManyListeners }
            task = Task { try await self.startListener(targetPort: port) }
            starting[port] = task
        }
        do {
            let local = try await task.value
            guard !closed else { throw CancellationError() }
            return ("127.0.0.1", local)
        } catch {
            starting[port] = nil
            throw error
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
        listeners[targetPort] = (listener, localPort)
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
            rewriter: LoopbackHTTPRewriter(virtualHost: virtualHost, authorityHost: authorityHost, port: targetPort),
            candidates: target.candidates,
            targetPort: targetPort,
            routeLabel: routeLabel,
            onClose: { [weak self] in Task { await self?.forget(id) } })
        connections[id] = pair
        pair.start()
    }

    private func forget(_ id: UUID) {
        connections.removeValue(forKey: id)
    }

    func close() {
        closed = true
        for task in starting.values { task.cancel() }
        starting.removeAll()
        for entry in listeners.values { entry.listener.cancel() }
        listeners.removeAll()
        for connection in connections.values { connection.cancel() }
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
            let output = data ?? Data()
            if !output.isEmpty {
                do { try self.rewriter.serverBytes(output) }
                catch {
                    self.fail("upgrade response rejected: \(error)")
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
