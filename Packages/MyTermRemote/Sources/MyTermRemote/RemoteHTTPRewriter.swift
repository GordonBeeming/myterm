import Foundation

/// Makes one connection through the proxy look to a dev server like a browser on its own machine,
/// and makes its answers fit the name the browser knows it by.
///
/// Only headers change: `Host`, `Origin` and `Referer` on the way in, and `Location`, cookie domains,
/// `Access-Control-Allow-Origin` and the content security policy on the way out. Bodies are passed
/// through byte for byte, and so is anything that is not HTTP/1, TLS included.
struct RemoteHTTPRewriter {
    private enum Body {
        case head
        case bytes(Int)
        case chunkSize
        /// The chunk and the line break after it.
        case chunk(Int)
        case trailers
        /// Anything from here is not ours to read.
        case opaque
    }

    private static let maximumHead = 128 * 1_024
    private static let end = Data("\r\n\r\n".utf8)
    private static let line = Data("\r\n".utf8)

    /// The virtual name the connection was made to.
    private let virtual: String
    private let real: String
    private let scopeLabel: String
    private var request = Body.head
    private var response = Body.head
    private var requestHeld = Data()
    private var responseHeld = Data()
    /// The methods of the requests not yet answered: a `HEAD` answer has headers and no body.
    private var asked: [String] = []

    /// nil for a host that is not one of the virtual names, which needs nothing changed.
    init?(host: String) {
        guard let decoded = RemoteLoopback.decoded(host) else { return nil }
        virtual = host.lowercased()
        real = decoded.host
        scopeLabel = decoded.scopeLabel
    }

    /// What to send the server for these bytes from the browser.
    mutating func outbound(_ bytes: Data) -> Data {
        requestHeld.append(bytes)
        return drain(isRequest: true)
    }

    /// What to give the browser for these bytes from the server.
    mutating func inbound(_ bytes: Data) -> Data {
        responseHeld.append(bytes)
        return drain(isRequest: false)
    }

    /// What was being held for the rest of a head that is never coming.
    mutating func remaining() -> Data {
        defer { responseHeld = Data() }
        return responseHeld
    }

    private mutating func drain(isRequest: Bool) -> Data {
        var held = isRequest ? requestHeld : responseHeld
        var state = isRequest ? request : response
        defer {
            if isRequest {
                requestHeld = held
                request = state
            } else {
                responseHeld = held
                response = state
            }
        }
        var out = Data()
        while !held.isEmpty {
            switch state {
            case .opaque:
                out.append(held)
                held = Data()
            case .bytes(let count), .chunk(let count):
                let taken = Data(held.prefix(count))
                held = Data(held.dropFirst(taken.count))
                out.append(taken)
                let left = count - taken.count
                if case .chunk = state {
                    state = left == 0 ? .chunkSize : .chunk(left)
                } else {
                    state = left == 0 ? .head : .bytes(left)
                }
            case .chunkSize:
                guard let found = held.range(of: Self.line) else { return out }
                let text = String(decoding: held[held.startIndex..<found.lowerBound], as: UTF8.self)
                let digits = text.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
                guard let size = Int(digits, radix: 16), size >= 0, size < Int.max - 2 else {
                    state = .opaque
                    continue
                }
                out.append(Data(held[held.startIndex..<found.upperBound]))
                held = Data(held[found.upperBound...])
                state = size == 0 ? .trailers : .chunk(size + 2)
            case .trailers:
                guard let found = held.range(of: Self.line) else { return out }
                let last = found.lowerBound == held.startIndex
                out.append(Data(held[held.startIndex..<found.upperBound]))
                held = Data(held[found.upperBound...])
                if last { state = .head }
            case .head:
                // TLS and other protocols do not start with a capital letter, as a method and
                // "HTTP/" do.
                guard let first = held.first, (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(first) else {
                    state = .opaque
                    continue
                }
                guard let found = held.range(of: Self.end) else {
                    if held.count > Self.maximumHead {
                        state = .opaque
                        continue
                    }
                    return out
                }
                // Header bytes outside ASCII are rare and have to survive, which Latin-1 allows.
                let text = String(data: Data(held[held.startIndex..<found.lowerBound]), encoding: .isoLatin1) ?? ""
                let changed = isRequest ? rewritten(request: text, then: &state)
                    : rewritten(response: text, then: &state)
                out.append(changed.data(using: .isoLatin1) ?? Data(changed.utf8))
                out.append(Self.end)
                held = Data(held[found.upperBound...])
            }
        }
        return out
    }

    private mutating func rewritten(request head: String, then state: inout Body) -> String {
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst()
        let parts = first.split(separator: " ")
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else {
            state = .opaque
            return head
        }
        asked.append(String(parts[0]))
        var length = 0
        var chunked = false
        var upgrading = false
        lines = lines.map { line in
            guard let (name, value) = Self.header(line) else { return line }
            switch name.lowercased() {
            case "host", "origin", "referer":
                return "\(name): \(unmasked(value))"
            case "content-length":
                length = Int(value) ?? 0
            case "transfer-encoding":
                chunked = value.lowercased().contains("chunked")
            case "upgrade":
                upgrading = true
            default:
                break
            }
            return line
        }
        // After an upgrade the bytes are the new protocol's, and nothing is sent before the answer.
        state = upgrading ? .opaque : chunked ? .chunkSize : length > 0 ? .bytes(length) : .head
        return ([first] + lines).joined(separator: "\r\n")
    }

    private mutating func rewritten(response head: String, then state: inout Body) -> String {
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst()
        let parts = first.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), let status = Int(parts[1]) else {
            state = .opaque
            return head
        }
        var length: Int?
        var chunked = false
        lines = lines.map { line in
            guard let (name, value) = Self.header(line) else { return line }
            switch name.lowercased() {
            case "location", "content-location", "access-control-allow-origin":
                // `login`, `*` and `null` name no host; only an address with one is changed.
                return Self.namesAHost(value) ? "\(name): \(masked(value))" : line
            case "set-cookie":
                return "\(name): \(cookie(value))"
            case "content-security-policy", "content-security-policy-report-only":
                return "\(name): \(policy(value))"
            case "content-length":
                length = Int(value)
            case "transfer-encoding":
                chunked = value.lowercased().contains("chunked")
            default:
                break
            }
            return line
        }
        if status == 101 {
            state = .opaque
        } else if (100..<200).contains(status) {
            state = .head
        } else {
            let method = asked.isEmpty ? "" : asked.removeFirst()
            if method == "HEAD" || status == 204 || status == 304 {
                state = .head
            } else if chunked {
                state = .chunkSize
            } else if let length {
                state = length > 0 ? .bytes(length) : .head
            } else {
                // Ends when the connection does.
                state = .opaque
            }
        }
        return ([first] + lines).joined(separator: "\r\n")
    }

    private static func header(_ line: String) -> (String, String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        return (String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
    }

    /// An address with a virtual name in it, as the server knows that host.
    private func unmasked(_ value: String) -> String {
        replacingHost(in: value) { RemoteLoopback.realHost($0).map(Self.bracketed) }
    }

    /// An address of the server's network, under the name the browser knows it by.
    private func masked(_ value: String) -> String {
        replacingHost(in: value) { host in
            guard RemoteLoopback.isOnServer(host) else { return nil }
            return RemoteLoopback.virtualHost(for: host, scopeLabel: scopeLabel)
        }
    }

    /// An absolute address, or one that only leaves out the scheme.
    private static func namesAHost(_ value: String) -> Bool {
        value.range(of: "^([a-zA-Z][a-zA-Z0-9+.-]*:)?//", options: .regularExpression) != nil
    }

    private static func bracketed(_ host: String) -> String {
        host.contains(":") ? "[" + host + "]" : host
    }

    /// Replaces the host of an absolute address, or of a bare `host:port`, leaving the rest as it is
    /// written: parsing and rebuilding would change spellings a server compares exactly.
    private func replacingHost(in value: String, _ replacement: (String) -> String?) -> String {
        var start = value.startIndex
        if let scheme = value.range(of: "//") {
            start = scheme.upperBound
        } else if value.hasPrefix("/") {
            return value
        }
        var end = value[start...].firstIndex { "/?#".contains($0) } ?? value.endIndex
        if let at = value[start..<end].lastIndex(of: "@") { start = value.index(after: at) }
        if value[start..<end].hasPrefix("["), let close = value[start..<end].firstIndex(of: "]") {
            end = value.index(after: close)
        } else if let colon = value[start..<end].lastIndex(of: ":") {
            end = colon
        }
        guard start < end, let new = replacement(String(value[start..<end])) else { return value }
        return value[..<start] + new + value[end...]
    }

    private func cookie(_ value: String) -> String {
        value.split(separator: ";", omittingEmptySubsequences: false).map { part in
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "domain"
            else { return String(part) }
            let domain = RemoteLoopback.normalizedHost(pair[1].trimmingCharacters(in: .whitespaces))
            guard RemoteLoopback.isOnServer(domain) else { return String(part) }
            return " Domain=" + RemoteLoopback.virtualHost(for: domain, scopeLabel: scopeLabel)
        }.joined(separator: ";")
    }

    private func policy(_ value: String) -> String {
        value.split(separator: " ", omittingEmptySubsequences: false).map { source -> String in
            let text = String(source)
            let bare = text.hasSuffix(";") || text.hasSuffix(",") ? String(text.dropLast()) : text
            // Only sources that name a host: a scheme, or a port.
            guard bare.contains("//") || bare.contains(":"), !bare.hasSuffix(":"), !bare.hasPrefix("'")
            else { return text }
            return masked(bare) + text.dropFirst(bare.count)
        }.joined(separator: " ")
    }
}
