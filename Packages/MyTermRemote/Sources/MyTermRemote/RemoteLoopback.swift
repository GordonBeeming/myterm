import Foundation

/// Which addresses belong to a server's own network, and the names they go by inside WebKit.
///
/// WebKit sends loopback and private addresses straight to this device, past any proxy, so a tab of
/// another server reaches them under a name that only its proxy understands. The name spells out the
/// host it stands for, so the proxy, the page and the address bar all read it without a table.
public enum RemoteLoopback {
    /// Under `localhost`, which WebKit treats as a secure context as it does the real one, and which
    /// it still sends through a proxy.
    public static let loopbackSuffix = "myterm-loopback.localhost"
    /// A private address is not a secure context when browsed directly, so it is not one here.
    public static let localSuffix = "myterm-local.invalid"
    static let localEndings = [".local", ".internal", ".lan", ".home.arpa"]
    /// A DNS label holds 63 characters, two of which mark ours.
    private static let piece = 60

    public static func normalizedHost(_ host: String) -> String {
        let dots = CharacterSet(charactersIn: ".")
        var value = host.lowercased().trimmingCharacters(in: dots)
        if value.hasPrefix("["), value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: dots)
        }
        return value
    }

    public static func isLoopback(_ host: String) -> Bool {
        let value = normalizedHost(host)
        guard !isVirtual(value) else { return false }
        if value == "localhost" || value.hasSuffix(".localhost") { return true }
        if value.contains(":") {
            var six = in6_addr()
            guard value.withCString({ inet_pton(AF_INET6, $0, &six) }) == 1 else { return false }
            return withUnsafeBytes(of: &six) { $0.dropLast().allSatisfy { $0 == 0 } && $0.last == 1 }
        }
        var four = in_addr()
        guard value.withCString({ inet_aton($0, &four) }) == 1 else { return false }
        return UInt32(bigEndian: four.s_addr) >> 24 == 127
    }

    /// Whether the server, not this device, has to make the connection: loopback, any address
    /// written as numbers, and names that only mean something on the server's network.
    public static func isOnServer(_ host: String) -> Bool {
        let value = normalizedHost(host)
        guard !value.isEmpty, !isVirtual(value) else { return false }
        if isLoopback(value) || value.contains(":") || !value.contains(".") { return true }
        var four = in_addr()
        if value.withCString({ inet_aton($0, &four) }) == 1 { return true }
        return localEndings.contains { value.hasSuffix($0) }
    }

    public static func isVirtual(_ host: String) -> Bool {
        let value = host.lowercased()
        return value.hasSuffix("." + loopbackSuffix) || value.hasSuffix("." + localSuffix)
    }

    /// What separates one browser profile's names from another's.
    public static func scopeLabel(_ scope: UUID) -> String {
        "s-" + scope.uuidString.lowercased().filter { $0 != "-" }.prefix(16)
    }

    public static func virtualHost(for host: String, scope: UUID) -> String {
        virtualHost(for: host, scopeLabel: scopeLabel(scope))
    }

    static func virtualHost(for host: String, scopeLabel: String) -> String {
        let value = normalizedHost(host)
        let hex = value.utf8.map { String(format: "%02x", $0) }.joined()
        let labels = stride(from: 0, to: hex.count, by: piece).map {
            "h-" + hex.dropFirst($0).prefix(piece)
        }
        return (labels + [scopeLabel, isLoopback(value) ? loopbackSuffix : localSuffix]).joined(separator: ".")
    }

    /// The host a virtual name stands for, or nil for any other name.
    public static func realHost(_ virtual: String) -> String? {
        decoded(virtual)?.host
    }

    static func decoded(_ virtual: String) -> (host: String, scopeLabel: String)? {
        guard isVirtual(virtual) else { return nil }
        var hex = ""
        for label in virtual.lowercased().split(separator: ".") {
            if label.hasPrefix("h-") {
                hex += label.dropFirst(2)
            } else {
                guard label.hasPrefix("s-"), !hex.isEmpty, hex.count % 2 == 0 else { return nil }
                var bytes: [UInt8] = []
                var rest = Substring(hex)
                while !rest.isEmpty {
                    guard let byte = UInt8(rest.prefix(2), radix: 16) else { return nil }
                    bytes.append(byte)
                    rest = rest.dropFirst(2)
                }
                guard let host = String(bytes: bytes, encoding: .utf8) else { return nil }
                return (host, String(label))
            }
        }
        return nil
    }

    /// `url` under the name WebKit has to open it by, or nil when it needs no other.
    public static func virtualURL(_ url: URL, scope: UUID) -> URL? {
        guard ["http", "https", "ws", "wss"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host(percentEncoded: false), isOnServer(host),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.host = virtualHost(for: host, scope: scope)
        return components.url
    }

    /// The address as a person knows it.
    public static func realURL(_ url: URL) -> URL {
        guard let host = url.host(percentEncoded: false), let real = realHost(host),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.host = real.contains(":") ? "[" + real + "]" : real
        return components.url ?? url
    }

    /// Content blocker rules that stop a page from fetching a local address as written, which would
    /// reach this device.
    public static var blockingRules: String {
        get throws {
            var hosts = [
                "localhost\\.*[:/]", ".*\\.localhost\\.*[:/]", "\\[", "[a-z0-9_-]+\\.*[:/]",
            ]
            hosts += localEndings.map { "[^/:]*" + $0.replacingOccurrences(of: ".", with: "\\.") + "\\.*[:/]" }
            // Old IPv4 spellings mix decimal, octal and hexadecimal parts, one to four of them.
            for count in 2...4 {
                for mask in 0..<(1 << count) {
                    hosts.append((0..<count).map { mask & (1 << $0) == 0 ? "[0-9]+" : "0x[0-9a-f]+" }
                        .joined(separator: "\\.") + "\\.*[:/]")
                }
            }
            func rule(_ filter: String, _ action: String) -> [String: Any] {
                ["trigger": ["url-filter": filter, "url-filter-is-case-sensitive": false],
                 "action": ["type": action]]
            }
            let schemes = ["https?://", "wss?://"]
            var rules = schemes.flatMap { scheme in
                hosts.map { rule("^" + scheme + "([^/]*@)?" + $0, "block") }
            }
            // The virtual names end in `localhost` too, and are the ones that may load.
            let suffix = loopbackSuffix.replacingOccurrences(of: ".", with: "\\.")
            rules += schemes.map { rule("^" + $0 + "([^/@]*@)?[a-z0-9.-]*\\." + suffix + "[:/]", "ignore-previous-rules") }
            return String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
        }
    }

    /// A script to run at the start of every frame. In a page that came from the server it sends the
    /// page's own absolute addresses of the server's network to the server too; elsewhere it does
    /// nothing, so a public page still cannot reach in.
    ///
    /// - Parameter fileScheme: the scheme a client serves the server's files under, without a colon.
    /// - Parameter named: the server's hosts that the proxy lists under their own names. Their pages
    ///   are the server's too, and an address of one is left as it is.
    public static func pageScript(scope: UUID, fileScheme: String? = nil, named: [String] = []) -> String {
        let quoted = { (value: String) in "'" + value + "'" }
        let endings = localEndings.map(quoted).joined(separator: ",")
        let file = fileScheme.map { "location.protocol === '\($0):' || " } ?? ""
        // A host name holds no quote or backslash; anything that does is not one.
        let names = named.filter { !$0.contains("'") && !$0.contains("\\") }.map(quoted).joined(separator: ",")
        return """
        (() => {
          const ours = ['.\(loopbackSuffix)', '.\(localSuffix)'];
          const isOurs = host => ours.some(end => host.endsWith(end));
          const named = [\(names)];
          if (!(\(file)isOurs(location.hostname) || named.includes(location.hostname))) return;
          const onServer = host => {
            const name = host.toLowerCase().replace(/^\\[|\\]$/g, '').replace(/^\\.+|\\.+$/g, '');
            if (!name || isOurs(name) || named.includes(name)) return null;
            const yes = name === 'localhost' || name.endsWith('.localhost') || name.includes(':')
              || !name.includes('.') || /^\\d+\\.\\d+\\.\\d+\\.\\d+$/.test(name)
              || [\(endings)].some(end => name.endsWith(end));
            return yes ? name : null;
          };
          const loopback = name => name === 'localhost' || name.endsWith('.localhost') || name === '::1'
            || /^127\\.\\d+\\.\\d+\\.\\d+$/.test(name);
          const virtual = name => {
            const hex = Array.from(new TextEncoder().encode(name), b => b.toString(16).padStart(2, '0')).join('');
            const labels = hex.match(/.{1,\(piece)}/g).map(part => 'h-' + part);
            return [...labels, '\(scopeLabel(scope))',
              loopback(name) ? '\(loopbackSuffix)' : '\(localSuffix)'].join('.');
          };
          // Anything that is not an absolute address of the server's network is left exactly as it was.
          const map = value => {
            let url;
            try { url = new URL(value, document.baseURI); } catch { return value; }
            if (!/^(https?|wss?):$/.test(url.protocol)) return value;
            const name = onServer(url.hostname);
            if (!name) return value;
            url.hostname = virtual(name);
            return url.href;
          };
          const fetching = window.fetch;
          window.fetch = function (input, init) {
            if (input instanceof Request) {
              const url = map(input.url);
              if (url !== input.url) input = new Request(url, input);
            } else {
              input = map(String(input));
            }
            return fetching.call(this, input, init);
          };
          const opening = XMLHttpRequest.prototype.open;
          XMLHttpRequest.prototype.open = function (method, url, ...rest) {
            return opening.call(this, method, map(String(url)), ...rest);
          };
          for (const kind of ['WebSocket', 'EventSource']) {
            if (!window[kind]) continue;
            window[kind] = new Proxy(window[kind], {
              construct(target, args, caller) {
                if (args.length) args[0] = map(String(args[0]));
                return Reflect.construct(target, args, caller);
              }
            });
          }
          if (navigator.sendBeacon) {
            const beacon = navigator.sendBeacon.bind(navigator);
            navigator.sendBeacon = (url, data) => beacon(map(String(url)), data);
          }
          const popup = window.open;
          window.open = function (url, ...rest) {
            return popup.call(this, url === undefined ? url : map(String(url)), ...rest);
          };
          const attributes = ['src', 'href', 'action', 'formaction', 'poster', 'data'];
          const setting = Element.prototype.setAttribute;
          Element.prototype.setAttribute = function (name, value) {
            const mapped = attributes.includes(String(name).toLowerCase()) ? map(String(value)) : value;
            return setting.call(this, name, mapped);
          };
          for (const [type, property] of [
            ['HTMLImageElement', 'src'], ['HTMLScriptElement', 'src'], ['HTMLIFrameElement', 'src'],
            ['HTMLLinkElement', 'href'], ['HTMLAnchorElement', 'href'], ['HTMLFormElement', 'action'],
            ['HTMLMediaElement', 'src'], ['HTMLSourceElement', 'src'], ['HTMLInputElement', 'formAction'],
            ['HTMLButtonElement', 'formAction'], ['HTMLEmbedElement', 'src'], ['HTMLObjectElement', 'data']
          ]) {
            const prototype = window[type] && window[type].prototype;
            const described = prototype && Object.getOwnPropertyDescriptor(prototype, property);
            if (!described || !described.set) continue;
            Object.defineProperty(prototype, property, {
              ...described,
              set(value) { described.set.call(this, map(String(value))); }
            });
          }
          // Elements written into the HTML itself never pass through a setter.
          const repair = element => {
            let changed = false;
            for (const name of attributes) {
              const value = element.getAttribute(name);
              if (value === null || !/^\\s*(https?:|wss?:)?\\/\\//i.test(value)) continue;
              const mapped = map(value);
              if (mapped === value) continue;
              setting.call(element, name, mapped);
              changed = true;
            }
            // A script that was refused under its first address does not run again by itself.
            if (changed && element.tagName === 'SCRIPT' && element.parentNode) {
              const again = document.createElement('script');
              for (const attribute of element.attributes) setting.call(again, attribute.name, attribute.value);
              again.async = element.async;
              element.replaceWith(again);
            }
          };
          const walk = node => {
            if (node.nodeType !== 1) return;
            repair(node);
            node.querySelectorAll('[src],[href],[action],[formaction],[poster],[data]').forEach(repair);
          };
          new MutationObserver(records => {
            for (const record of records) {
              if (record.type === 'attributes') repair(record.target);
              else record.addedNodes.forEach(walk);
            }
          }).observe(document, { subtree: true, childList: true, attributes: true, attributeFilter: attributes });
          addEventListener('submit', event => {
            if (event.target instanceof Element) repair(event.target);
            if (event.submitter) repair(event.submitter);
          }, true);
          const submitting = HTMLFormElement.prototype.submit;
          HTMLFormElement.prototype.submit = function () {
            repair(this);
            return submitting.call(this);
          };
        })();
        """
    }
}
