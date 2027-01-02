import Foundation

/// Which network a host has to be reached from.
public enum RemoteHostPlacement: Sendable, Equatable {
    case device
    /// Only the pane's server can reach it, or only the server knows what it means.
    case server
}

/// The addresses a host name has on this device, empty when it has none.
public typealias RemoteNameResolver = @Sendable (String) async -> [Data]

extension RemoteLoopback {
    /// A name that means nothing here, or that leads to a private address, is the server's to reach:
    /// private DNS is answered differently on different networks.
    public static func placement(of host: String,
                                 resolve: RemoteNameResolver = RemoteNames.system) async -> RemoteHostPlacement {
        if isVirtual(host) || isOnServer(host) { return .server }
        let addresses = await resolve(normalizedHost(host))
        return addresses.isEmpty || addresses.contains(where: RemoteNames.isPrivate) ? .server : .device
    }

    /// WebKit connects to these itself whatever the proxy says, so they need a made-up name. Every
    /// other name goes to a proxy that lists it, and keeps its own name in TLS and `Host`.
    public static func needsVirtualName(_ host: String) -> Bool {
        let value = normalizedHost(host)
        var four = in_addr()
        return isLoopback(value) || value.contains(":") || value.withCString { inet_aton($0, &four) } == 1
    }
}

public enum RemoteNames {
    /// An unanswered lookup counts as no address.
    public static let system: RemoteNameResolver = { host in
        await withCheckedContinuation { continuation in
            let answer = Once(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_socktype = SOCK_STREAM
                var list: UnsafeMutablePointer<addrinfo>?
                var found: [Data] = []
                if getaddrinfo(host, nil, &hints, &list) == 0 {
                    var next = list
                    while let entry = next {
                        if let address = entry.pointee.ai_addr {
                            if entry.pointee.ai_family == AF_INET {
                                address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                                    found.append(withUnsafeBytes(of: $0.pointee.sin_addr) { Data($0) })
                                }
                            } else if entry.pointee.ai_family == AF_INET6 {
                                address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                                    found.append(withUnsafeBytes(of: $0.pointee.sin6_addr) { Data($0) })
                                }
                            }
                        }
                        next = entry.pointee.ai_next
                    }
                    freeaddrinfo(list)
                }
                answer.resume(found)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { answer.resume([]) }
        }
    }

    /// Whether an address, four or sixteen bytes, is on a network rather than on the internet.
    static func isPrivate(_ address: Data) -> Bool {
        var bytes = [UInt8](address)
        if bytes.count == 16 {
            // An IPv4 address written as IPv6 is still that address.
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
                bytes = Array(bytes.suffix(4))
            } else {
                let local = bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] <= 1
                return local || bytes[0] & 0xfe == 0xfc || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
            }
        }
        guard bytes.count == 4 else { return true }
        switch (bytes[0], bytes[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168): return true
        case (172, let second): return (16...31).contains(second)
        // Carrier-grade NAT space, which private overlay networks use.
        case (100, let second): return (64...127).contains(second)
        default: return false
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[Data], Never>?

        init(_ continuation: CheckedContinuation<[Data], Never>) { self.continuation = continuation }

        func resume(_ value: [Data]) {
            let waiting = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: value)
        }
    }
}

/// What one browser tab of a server may reach on that server's network, and how it gets there.
/// The Mac and the phone both decide with this, so a public page can reach in on neither.
@MainActor
public final class RemoteTabReach {
    public enum Refusal: LocalizedError, Equatable {
        case publicPage

        public var errorDescription: String? {
            "A public page cannot open an address on the server's own network. Type it in the address bar."
        }
    }

    public let scope: UUID
    private let fileScheme: String?
    private let resolve: RemoteNameResolver
    /// The server's hosts this tab was opened for, or went to from one of its own pages.
    private var opened: Set<String> = []
    /// Those of them that keep their own names, which the proxy has to list.
    public private(set) var proxiedNames: Set<String> = []

    /// - Parameter fileScheme: the scheme a client serves the server's files under, without a colon.
    public init(scope: UUID, fileScheme: String? = nil, resolve: @escaping RemoteNameResolver = RemoteNames.system) {
        self.scope = scope
        self.fileScheme = fileScheme
        self.resolve = resolve
    }

    /// What the proxy takes. Never more than this: whatever it takes is reached from the server.
    public var matchDomains: [String] {
        [RemoteLoopback.loopbackSuffix, RemoteLoopback.localSuffix] + proxiedNames.sorted()
    }

    /// The person, or the app for them, asks for `url`. Gives what WebKit has to load.
    public func open(_ url: URL) async -> URL {
        guard let host = Self.webHost(url),
              await RemoteLoopback.placement(of: host, resolve: resolve) == .server else { return url }
        return reach(host, by: url)
    }

    /// A page asks for `url`: a link, a redirect, a popup, a form. `page` is the one asking.
    /// - Parameter inFrame: the address is for a frame inside a page, where nobody chose to go.
    public func follow(_ url: URL, from page: URL?, inFrame: Bool = false) async throws -> URL {
        guard let host = Self.webHost(url) else { return url }
        // Asked before anything is looked up, so that a slow answer cannot change who was asking.
        let isFromServer = isOnServer(page)
        let known = opened.contains(Self.real(host))
        if !known, await RemoteLoopback.placement(of: host, resolve: resolve) == .device { return url }
        // A sign-in elsewhere may send the tab back to where it has been.
        guard isFromServer || (known && !inFrame) else { throw Refusal.publicPage }
        return reach(host, by: url)
    }

    private func isOnServer(_ page: URL?) -> Bool {
        guard let page else { return false }
        if page.isFileURL || (fileScheme != nil && page.scheme == fileScheme) { return true }
        guard let host = page.host(percentEncoded: false) else { return false }
        return RemoteLoopback.isVirtual(host) || opened.contains(RemoteLoopback.normalizedHost(host))
    }

    private static func webHost(_ url: URL) -> String? {
        guard ["http", "https", "ws", "wss"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url.host(percentEncoded: false)
    }

    private static func real(_ host: String) -> String {
        RemoteLoopback.normalizedHost(RemoteLoopback.realHost(host) ?? host)
    }

    private func reach(_ host: String, by url: URL) -> URL {
        let name = Self.real(host)
        opened.insert(name)
        if RemoteLoopback.isVirtual(host) { return url }
        guard RemoteLoopback.needsVirtualName(name) else {
            proxiedNames.insert(name)
            return url
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.host = RemoteLoopback.virtualHost(for: name, scope: scope)
        return components.url ?? url
    }

    /// Content blocker rules. A page that is not the server's loads nothing from the server's
    /// network, and no page loads a local address as written, which would reach this device.
    public var contentRules: String {
        get throws { try contentRules(alsoProxied: []) }
    }

    /// - Parameter alsoProxied: names the proxy lists for other tabs of the same data store. The
    ///   proxy takes them from this tab too, so its public pages have to be kept from them as well.
    public func contentRules(alsoProxied: Set<String>) throws -> String {
        func escaped(_ hosts: Set<String>) -> [String] {
            hosts.sorted().map { NSRegularExpression.escapedPattern(for: $0) }
        }
        let own = escaped(proxiedNames)
        let names = escaped(proxiedNames.union(alsoProxied))
        let virtual = [RemoteLoopback.loopbackSuffix, RemoteLoopback.localSuffix]
            .map { "[a-z0-9.-]*\\." + NSRegularExpression.escapedPattern(for: $0) }
        let web = ["https?://", "wss?://"]
        var serverPages = (virtual + own).map { "^https?://" + $0 + "\\.*[:/]" }
        if let fileScheme { serverPages.append("^" + fileScheme + ":") }
        guard var rules = try JSONSerialization.jsonObject(with: Data(RemoteLoopback.blockingRules.utf8))
                as? [[String: Any]] else { throw RemoteError.invalidMessage }
        // Only the page that made a blob can have given it its address.
        let serverFrames = serverPages + (virtual + own).map { "^blob:https?://" + $0 + "\\.*[:/]" }
        func rule(_ filter: String, _ action: String, unlessTop: [String]? = nil,
                  ifFrame: [String]? = nil, types: [String]? = nil) -> [String: Any] {
            var trigger: [String: Any] = ["url-filter": filter, "url-filter-is-case-sensitive": false]
            trigger["unless-top-url"] = unlessTop
            trigger["if-frame-url"] = ifFrame
            trigger["resource-type"] = types
            return ["trigger": trigger, "action": ["type": action]]
        }
        rules += web.flatMap { scheme in
            names.map { rule("^" + scheme + "([^/@]*@)?" + $0 + "\\.*[:/]", "ignore-previous-rules") }
        }
        rules += web.flatMap { scheme in
            (virtual + names).flatMap { name in
                let filter = "^" + scheme + "([^/@]*@)?" + name + "\\.*[:/]"
                // The frame that asks has to be the server's as well as the page around it: a server's
                // page may embed someone else's. `unless-frame-url` would say this in one rule, but
                // macOS 14 does not know it and would refuse the whole list.
                // A frame has no address yet while its own page loads, so that is let through here and
                // `follow` is asked about it, by the page that holds the frame.
                return [rule(filter, "block"), rule(filter, "ignore-previous-rules", ifFrame: serverFrames),
                        rule(filter, "ignore-previous-rules", types: ["document"]),
                        rule(filter, "block", unlessTop: serverPages)]
            }
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
    }

    /// For the start of every frame: sends a server page's absolute local addresses to the server.
    public var pageScript: String {
        RemoteLoopback.pageScript(scope: scope, fileScheme: fileScheme, named: proxiedNames.sorted())
    }
}
