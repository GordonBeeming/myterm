import Foundation

public struct WebLinkRule: Codable, Equatable, Hashable, Sendable {
    public var domain: String
    public var pathPrefix: String
    public var destination: WebLinkDestination

    public init(domain: String, pathPrefix: String = "", destination: WebLinkDestination) {
        self.domain = domain
        self.pathPrefix = pathPrefix
        self.destination = destination
    }

    public var hasValidDomain: Bool { normalizedDomain != nil }
    public var hasValidPath: Bool { normalizedPath != nil }

    private var normalizedDomain: String? {
        let input = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        let forbidden = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/\\?#@%:[]"))
        guard input.rangeOfCharacter(from: forbidden) == nil,
              let url = URL(string: "https://\(input)"),
              let host = url.host(percentEncoded: false),
              !host.isEmpty else { return nil }
        let canonical = Self.canonicalHost(host)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        let labels = canonical.split(separator: ".", omittingEmptySubsequences: false)
        guard canonical.utf8.count <= 253,
              labels.allSatisfy({ label in
                  !label.isEmpty && label.utf8.count <= 63
                      && label.first != "-" && label.last != "-"
                      && label.unicodeScalars.allSatisfy(allowed.contains)
              }) else { return nil }
        return canonical
    }

    private var normalizedPath: [String]? {
        let input = pathPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.isEmpty { return [] }
        guard input.hasPrefix("/"),
              input.rangeOfCharacter(from: CharacterSet(charactersIn: "?#\\")) == nil,
              let url = URL(string: "https://example.com\(input)") else { return nil }
        return Self.pathSegments(of: url)
    }

    private static func canonicalHost(_ host: String) -> String {
        let lowercase = host.lowercased()
        return lowercase.hasSuffix(".") ? String(lowercase.dropLast()) : lowercase
    }

    private static func pathSegments(of url: URL) -> [String]? {
        var segments: [String] = []
        let path = url.path(percentEncoded: true)
        for encoded in path.split(separator: "/", omittingEmptySubsequences: false).dropFirst() {
            // Decode each segment separately so an encoded slash cannot extend a path prefix.
            guard let segment = encoded.removingPercentEncoding else { return nil }
            switch segment {
            case ".": continue
            case "..": _ = segments.popLast()
            default: segments.append(segment)
            }
        }
        if segments.last == "" { segments.removeLast() }
        return segments
    }

    static func destination(for url: URL, rules: [Self]) -> WebLinkDestination? {
        guard !rules.isEmpty,
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host(percentEncoded: false) else { return nil }
        let domain = canonicalHost(host)
        let path = pathSegments(of: url)
        var destination: WebLinkDestination?
        var longestPrefix = -1
        for rule in rules where rule.normalizedDomain == domain {
            guard let prefix = rule.normalizedPath,
                  prefix.count > longestPrefix,
                  prefix.isEmpty || path?.starts(with: prefix) == true else { continue }
            longestPrefix = prefix.count
            destination = rule.destination
        }
        return destination
    }

    private enum CodingKeys: String, CodingKey {
        case domain, pathPrefix, destination
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decoder.recordKnownKeys(container.allKeys)
        self.init(
            domain: try container.decode(String.self, forKey: .domain),
            pathPrefix: try container.decode(String.self, forKey: .pathPrefix),
            destination: try container.decode(WebLinkDestination.self, forKey: .destination)
        )
    }
}
