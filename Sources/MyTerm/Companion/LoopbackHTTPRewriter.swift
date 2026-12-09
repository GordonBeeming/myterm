import Foundation

/// Rewrites both directions of one HTTP/1.1 stream so a dev server on the Mac sees the origin it
/// expects and the page keeps working under the virtual host. The phone addresses the server as
/// `<label>.myterm-loopback.invalid` (or `.myterm-local.invalid`) because WebKit never proxies a
/// literal loopback or private address; host checks in dev servers (Vite `allowedHosts`, Rails host
/// authorization) would otherwise refuse that name.
///
/// Client to server: `Host`, and `Origin`/`Referer` naming the virtual host, become the pane's own
/// host. Server to client: `Access-Control-Allow-Origin`, `Location` and a `Set-Cookie` `Domain`
/// naming the pane's host are mapped back so CORS, redirects and cookies still match the page.
///
/// Pure bytes-in, bytes-out state with no sockets, so framing and limits are unit-testable. Header
/// values are never logged or put in errors.
struct LoopbackHTTPRewriter {
    enum Failure: Error, Equatable { case headTooLarge, malformedHead, malformedBody, pipelineTooDeep }

    /// Bytes for each side after one `rewriteServerBytes` call.
    struct ServerOutput: Equatable {
        var toClient = Data()
        /// Client bytes that were held back while an upgrade was pending.
        var toUpstream = Data()
    }

    static let maxHeadBytes = 64 * 1_024
    private static let maxPipelinedRequests = 256

    fileprivate struct RequestInfo {
        let isHead: Bool
        let isUpgrade: Bool
    }

    private let heads: HeadRewriter
    private var requestFramer = HTTPMessageFramer()
    private var responseFramer = HTTPMessageFramer()
    private var requests: [RequestInfo] = []
    private var upgradePending = false
    private var pendingClient = Data()
    private var clientPassthrough = false
    private var serverPassthrough = false

    /// `authorityHost` is what the dev server should see: the pane's own host, IPv6 literals bracketed.
    /// `keepsCookieDomain` is for named loopback hosts: the Companion stores their imported cookies under
    /// `.<virtual host>`, so a server's `Domain` is pointed there rather than dropped, which keeps
    /// its expiries deleting the imported cookie. IP literals can't carry a cookie `Domain`, so it is removed.
    init(virtualHost: String, authorityHost: String = "localhost", port: UInt16, keepsCookieDomain: Bool = false) {
        heads = HeadRewriter(virtualHost: virtualHost.lowercased(), authorityHost: authorityHost.lowercased(),
                             port: port, keepsCookieDomain: keepsCookieDomain)
    }

    var isPassthrough: Bool { clientPassthrough }

    /// Returns the bytes to forward upstream. Throws when the stream must be closed.
    mutating func rewriteClientBytes(_ input: Data) throws -> Data {
        var output = Data()
        var pending = input
        while !pending.isEmpty {
            if clientPassthrough {
                output.append(pending)
                break
            }
            if upgradePending && requestFramer.atHead {
                // Nothing legitimate follows an upgrade request until the server answers, but if it
                // declines these bytes are ordinary requests that still need rewriting.
                guard pendingClient.count + pending.count <= Self.maxHeadBytes else { throw Failure.headTooLarge }
                pendingClient.append(pending)
                break
            }
            var framer = requestFramer
            var queue = requests
            var sawUpgrade = false
            let rewriter = heads
            try framer.advance(&pending, into: &output) { head in
                let (rewritten, info) = try rewriter.request(head)
                guard queue.count < Self.maxPipelinedRequests else { throw Failure.pipelineTooDeep }
                queue.append(info)
                if info.isUpgrade { sawUpgrade = true }
                return rewritten
            }
            requestFramer = framer
            requests = queue
            if sawUpgrade { upgradePending = true }
        }
        return output
    }

    /// Returns what to send on to the client, plus any held client bytes that are now safe to send.
    mutating func rewriteServerBytes(_ input: Data) throws -> ServerOutput {
        var result = ServerOutput()
        var pending = input
        while !pending.isEmpty {
            if serverPassthrough {
                result.toClient.append(pending)
                break
            }
            var framer = responseFramer
            var queue = requests
            var events: [HeadRewriter.ResponseEvent] = []
            let rewriter = heads
            try framer.advance(&pending, into: &result.toClient) { head in
                let (rewritten, event) = try rewriter.response(head, requests: &queue)
                events.append(event)
                return rewritten
            }
            responseFramer = framer
            requests = queue
            for event in events {
                switch event {
                case .none:
                    break
                case .switching:
                    serverPassthrough = true
                    clientPassthrough = true
                    upgradePending = false
                    result.toUpstream.append(pendingClient)
                    pendingClient = Data()
                case .declined:
                    guard upgradePending else { break }
                    upgradePending = false
                    let held = pendingClient
                    pendingClient = Data()
                    result.toUpstream.append(try rewriteClientBytes(held))
                }
            }
        }
        return result
    }
}

/// Splits an HTTP authority into its host (brackets kept) and `:port` suffix, or nil when it has
/// user info or a malformed port.
private func splitAuthority(_ authority: String) -> (host: String, port: String)? {
    guard !authority.contains("@") else { return nil }
    let host: String
    let rest: String
    if authority.hasPrefix("[") {
        guard let close = authority.firstIndex(of: "]") else { return nil }
        host = String(authority[...close])
        rest = String(authority[authority.index(after: close)...])
    } else if let colon = authority.lastIndex(of: ":") {
        host = String(authority[..<colon])
        rest = String(authority[colon...])
    } else {
        host = authority
        rest = ""
    }
    guard !host.isEmpty else { return nil }
    guard rest.isEmpty || (rest.hasPrefix(":") && rest.count > 1 && rest.dropFirst().utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }) else {
        return nil
    }
    return (host, rest)
}

/// `//<from>[:port]<rest>` becomes `//<to>[:port]<rest>`: a network-path reference keeps the page's scheme.
private func mapNetworkPathReference(_ value: String, from: String, to: String) -> String? {
    guard value.hasPrefix("//") else { return nil }
    let rest = value.dropFirst(2)
    let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
    guard let parts = splitAuthority(String(rest[..<end]).lowercased()), parts.host == from else { return nil }
    return "//" + to + parts.port + rest[end...]
}

/// `http://<from>[:port]<rest>` becomes `http://<to>[:port]<rest>`. The port is kept as sent so a
/// cross-port request still looks cross-origin to the dev server's CORS check.
private func mapAbsoluteURL(_ value: String, from: String, to: String) -> String? {
    let scheme = "http://"
    guard value.lowercased().hasPrefix(scheme) else { return nil }
    let rest = value.dropFirst(scheme.count)
    let end = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
    guard let parts = splitAuthority(String(rest[..<end]).lowercased()), parts.host == from else { return nil }
    return scheme + to + parts.port + rest[end...]
}

private struct HeadRewriter {
    enum ResponseEvent { case none, switching, declined }

    let virtualHost: String
    let authorityHost: String
    let port: UInt16
    let keepsCookieDomain: Bool

    private var hostHeader: String { port == 80 ? authorityHost : "\(authorityHost):\(port)" }
    private var bareAuthorityHost: String {
        authorityHost.hasPrefix("[") ? String(authorityHost.dropFirst().dropLast()) : authorityHost
    }

    private func lines(of head: Data) throws -> [String] {
        guard let text = String(data: head, encoding: .isoLatin1) else { throw LoopbackHTTPRewriter.Failure.malformedHead }
        var lines = text.components(separatedBy: "\r\n")
        guard lines.count >= 3, lines.removeLast().isEmpty, lines.removeLast().isEmpty else {
            throw LoopbackHTTPRewriter.Failure.malformedHead
        }
        // A bare CR or LF inside a line is how request smuggling hides a second message.
        guard !lines.contains(where: { $0.contains("\n") || $0.contains("\r") }) else {
            throw LoopbackHTTPRewriter.Failure.malformedHead
        }
        return lines
    }

    /// Calls `visit` with each header's name and trimmed value; a non-nil return replaces the line's value.
    private func forEachHeader(_ lines: inout [String], _ visit: (String, String) throws -> String?) throws {
        for index in 1..<lines.count {
            let line = lines[index]
            guard let first = line.first, first != " ", first != "\t",
                  let colon = line.firstIndex(of: ":") else { throw LoopbackHTTPRewriter.Failure.malformedHead }
            let name = String(line[..<colon])
            guard !name.isEmpty, !name.contains(" "), !name.contains("\t") else { throw LoopbackHTTPRewriter.Failure.malformedHead }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let replacement = try visit(name, value) { lines[index] = "\(name): \(replacement)" }
        }
    }

    private func encode(_ lines: [String]) throws -> Data {
        guard let data = (lines.joined(separator: "\r\n") + "\r\n\r\n").data(using: .isoLatin1) else {
            throw LoopbackHTTPRewriter.Failure.malformedHead
        }
        return data
    }

    func request(_ head: Data) throws -> (HTTPMessageFramer.Head, LoopbackHTTPRewriter.RequestInfo) {
        var parsed = try lines(of: head)
        let requestLine = parsed[0].split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, !requestLine[0].isEmpty, !requestLine[1].isEmpty,
              requestLine[2].hasPrefix("HTTP/1.") else { throw LoopbackHTTPRewriter.Failure.malformedHead }
        var contentLength: Int?
        var chunked = false
        var upgrade = false
        try forEachHeader(&parsed) { name, value in
            switch name.lowercased() {
            case "host":
                return hostHeader
            case "origin", "referer":
                return mapAbsoluteURL(value, from: virtualHost, to: authorityHost)
            case "content-length":
                contentLength = try Self.parseLength(value, previous: contentLength)
            case "transfer-encoding":
                let codings = value.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard codings.last == "chunked" else { throw LoopbackHTTPRewriter.Failure.malformedHead }
                chunked = true
            case "upgrade":
                upgrade = true
            default:
                break
            }
            return nil
        }
        guard !(chunked && contentLength != nil) else { throw LoopbackHTTPRewriter.Failure.malformedHead }
        let framing: HTTPMessageFramer.Framing = chunked ? .chunked : (contentLength.map { $0 > 0 ? .length($0) : .none } ?? .none)
        let info = LoopbackHTTPRewriter.RequestInfo(isHead: requestLine[0] == "HEAD", isUpgrade: upgrade)
        return (.init(bytes: try encode(parsed), framing: framing, stop: upgrade), info)
    }

    func response(_ head: Data, requests: inout [LoopbackHTTPRewriter.RequestInfo]) throws -> (HTTPMessageFramer.Head, ResponseEvent) {
        var parsed = try lines(of: head)
        let statusLine = parsed[0].split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard statusLine.count >= 2, statusLine[0].hasPrefix("HTTP/1."), statusLine[1].utf8.count == 3,
              let status = Int(statusLine[1]), (100...599).contains(status) else {
            throw LoopbackHTTPRewriter.Failure.malformedHead
        }
        var contentLength: Int?
        var chunked = false
        var otherCoding = false
        try forEachHeader(&parsed) { name, value in
            switch name.lowercased() {
            case "access-control-allow-origin":
                return mapAbsoluteURL(value, from: authorityHost, to: virtualHost)
            case "location":
                return mapAbsoluteURL(value, from: authorityHost, to: virtualHost)
                    ?? mapNetworkPathReference(value, from: authorityHost, to: virtualHost)
            case "set-cookie":
                return rewritingDomain(in: value)
            case "content-length":
                contentLength = try Self.parseLength(value, previous: contentLength)
            case "transfer-encoding":
                let codings = value.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                if codings.last == "chunked" { chunked = true } else { otherCoding = true }
            default:
                break
            }
            return nil
        }
        let rewritten = try encode(parsed)
        if status == 101 {
            // A 101 to a request that never asked to upgrade is a protocol error, not a pipe to open.
            guard let first = requests.first, first.isUpgrade else { throw LoopbackHTTPRewriter.Failure.malformedHead }
            requests.removeFirst()
            return (.init(bytes: rewritten, framing: .untilClose, stop: true), .switching)
        }
        // A 1xx answer precedes the real one and never consumes a request.
        if status < 200 { return (.init(bytes: rewritten, framing: .none), .none) }
        guard !requests.isEmpty else { throw LoopbackHTTPRewriter.Failure.malformedHead }
        let request = requests.removeFirst()
        let event: ResponseEvent = request.isUpgrade ? .declined : .none
        if request.isHead || status == 204 || status == 304 { return (.init(bytes: rewritten, framing: .none), event) }
        let framing: HTTPMessageFramer.Framing
        if chunked { framing = .chunked }
        else if otherCoding { framing = .untilClose }
        else if let contentLength { framing = contentLength > 0 ? .length(contentLength) : .none }
        else { framing = .untilClose }
        return (.init(bytes: rewritten, framing: framing), event)
    }

    private static func parseLength(_ value: String, previous: Int?) throws -> Int {
        guard !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let length = Int(value) else {
            throw LoopbackHTTPRewriter.Failure.malformedHead
        }
        if let previous, previous != length { throw LoopbackHTTPRewriter.Failure.malformedHead }
        return length
    }

    /// A `Domain` naming the pane's host would never match the virtual host. Named hosts point it at
    /// `.<virtual host>` (always with the dot, as the Companion stores it); IP literals drop it so the
    /// cookie is host-only. Other attributes keep their original spelling.
    private func rewritingDomain(in value: String) -> String? {
        let parts = value.split(separator: ";", omittingEmptySubsequences: false)
        var result: [Substring] = []
        var changed = false
        for (index, part) in parts.enumerated() {
            if index > 0 {
                let attribute = part.trimmingCharacters(in: .whitespaces)
                if let equals = attribute.firstIndex(of: "="),
                   attribute[..<equals].trimmingCharacters(in: .whitespaces).lowercased() == "domain" {
                    var domain = attribute[attribute.index(after: equals)...].trimmingCharacters(in: .whitespaces).lowercased()
                    if domain.hasPrefix(".") { domain.removeFirst() }
                    if domain == bareAuthorityHost || domain == authorityHost {
                        changed = true
                        if keepsCookieDomain {
                            let leading = part.prefix(while: { $0 == " " || $0 == "\t" })
                            let name = attribute[..<equals].trimmingCharacters(in: .whitespaces)
                            result.append(Substring("\(leading)\(name)=.\(virtualHost)"))
                        }
                        continue
                    }
                }
            }
            result.append(part)
        }
        return changed ? result.joined(separator: ";") : nil
    }
}

/// Follows one direction's message boundaries, handing each head to a rewriter and forwarding
/// bodies verbatim.
private struct HTTPMessageFramer {
    enum Framing { case none, length(Int), chunked, untilClose }
    struct Head {
        var bytes: Data
        var framing: Framing
        /// Stop consuming after this head; the caller decides what the remaining bytes are.
        var stop = false
    }

    private enum State {
        case head
        case body(remaining: Int)
        case chunkSize
        /// Counts the CRLF that follows every chunk's data.
        case chunkData(remaining: Int)
        case trailer
        case untilClose
    }

    private static let maxLineBytes = 4_096
    private var state = State.head
    private var buffer = Data()
    private var trailerBytes = 0

    var atHead: Bool {
        if case .head = state, buffer.isEmpty { return true }
        return false
    }

    mutating func advance(_ pending: inout Data, into output: inout Data, onHead: (Data) throws -> Head) throws {
        typealias Failure = LoopbackHTTPRewriter.Failure
        while !pending.isEmpty {
            switch state {
            case .untilClose:
                output.append(pending)
                pending = Data()
            case .head:
                let searchStart = max(0, buffer.count - 3)
                buffer.append(pending)
                pending = Data()
                guard let end = buffer.range(of: Data("\r\n\r\n".utf8), in: searchStart..<buffer.count) else {
                    guard buffer.count <= LoopbackHTTPRewriter.maxHeadBytes else { throw Failure.headTooLarge }
                    continue
                }
                guard end.upperBound <= LoopbackHTTPRewriter.maxHeadBytes else { throw Failure.headTooLarge }
                let raw = Data(buffer.prefix(end.upperBound))
                pending = Data(buffer.suffix(from: end.upperBound))
                buffer = Data()
                let head = try onHead(raw)
                output.append(head.bytes)
                switch head.framing {
                case .none: state = .head
                case .length(let length): state = length > 0 ? .body(remaining: length) : .head
                case .chunked: state = .chunkSize
                case .untilClose: state = .untilClose
                }
                if head.stop { return }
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
                guard let line = try takeLine(from: &pending, into: &output) else { continue }
                state = try Self.chunkState(forSizeLine: line)
                trailerBytes = 0
            case .trailer:
                guard let line = try takeLine(from: &pending, into: &output) else { continue }
                trailerBytes += line.count
                guard trailerBytes <= LoopbackHTTPRewriter.maxHeadBytes else { throw Failure.headTooLarge }
                if line == Data("\r\n".utf8) { state = .head }
            }
        }
    }

    /// Accumulates one line (through LF) into `buffer`, forwarding every byte verbatim.
    /// Returns the full line once its LF has been seen.
    private mutating func takeLine(from pending: inout Data, into output: inout Data) throws -> Data? {
        if let lineFeed = pending.firstIndex(of: 0x0A) {
            let consumed = pending.distance(from: pending.startIndex, to: lineFeed) + 1
            buffer.append(pending.prefix(consumed))
            output.append(pending.prefix(consumed))
            pending.removeFirst(consumed)
            guard buffer.count <= Self.maxLineBytes else { throw LoopbackHTTPRewriter.Failure.malformedBody }
            let line = buffer
            buffer = Data()
            return line
        }
        buffer.append(pending)
        output.append(pending)
        pending = Data()
        guard buffer.count <= Self.maxLineBytes else { throw LoopbackHTTPRewriter.Failure.malformedBody }
        return nil
    }

    private static func chunkState(forSizeLine line: Data) throws -> State {
        guard line.count >= 2, line.suffix(2) == Data("\r\n".utf8) else { throw LoopbackHTTPRewriter.Failure.malformedBody }
        let text = String(decoding: line.dropLast(2), as: UTF8.self)
        let sizeText = text.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
            .trimmingCharacters(in: .whitespaces)
        guard !sizeText.isEmpty, sizeText.utf8.count <= 15, let size = Int(sizeText, radix: 16), size >= 0 else {
            throw LoopbackHTTPRewriter.Failure.malformedBody
        }
        return size == 0 ? .trailer : .chunkData(remaining: size + 2)
    }
}
