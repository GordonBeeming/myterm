import CryptoKit
import Foundation
import MyTermCore
import MyTermPlatform
import MyTermRemote
import Network
import os
import WebKit

/// The browser tabs of other servers. Tabs of one server and browser profile share a data store and
/// the proxy that carries it, and no two servers share either.
@MainActor
final class RemoteBrowserSessions {
    typealias Client = @MainActor () throws -> AccountServerClient

    private var routes: [String: RemoteBrowserRoute] = [:]
    /// Replaced by tests, which have no private DNS of their own.
    var resolve: RemoteNameResolver

    init(resolve: @escaping RemoteNameResolver = RemoteNames.system) {
        self.resolve = resolve
    }

    func makeSession(
        serverID: String, profile: BrowserDataProfile, factory: any BrowserSessionFactory,
        client: @escaping Client
    ) -> BrowserSessionController {
        let key = serverID + "|" + profile.persistentStoreID.uuidString.lowercased()
        let route = routes[key] ?? RemoteBrowserRoute(identifier: Self.storeIdentifier(serverID: serverID, profile: profile))
        routes[key] = route
        route.users += 1

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = route.store
        let files = RemoteFileSchemeHandler { path, folder in
            // The handler lives on the main actor, where the client is looked up.
            AsyncThrowingStream.deferred { try await client().fileContents(path: path, within: folder) }
        }
        configuration.setURLSchemeHandler(files, forURLScheme: RemoteFileSchemeHandler.scheme)
        let controller = factory.makeSession(configuration: configuration)
        controller.addressing = RemoteBrowserAddressing(
            route: route, files: files, scopeID: profile.persistentStoreID, resolve: resolve, client: client
        ) { [weak self] in self?.release(key) }
        return controller
    }

    var routeCount: Int { routes.count }

    private func release(_ key: String) {
        guard let route = routes[key] else { return }
        route.users -= 1
        guard route.users <= 0 else { return }
        routes[key] = nil
        route.close()
    }

    static func storeIdentifier(serverID: String, profile: BrowserDataProfile) -> UUID {
        let input = "myterm-mac|server-browser|\(serverID)|\(profile.persistentStoreID.uuidString.lowercased())"
        var bytes = Array(SHA256.hash(data: Data(input.utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x80
        bytes[8] = bytes[8] & 0x3F | 0x80
        return NSUUID(uuidBytes: bytes) as UUID
    }
}

/// One data store and the way it reaches its server.
@MainActor
final class RemoteBrowserRoute {
    let store: WKWebsiteDataStore
    var users = 0
    private var tunnel: AccountBrowserTunnel?
    private var endpoint: RemoteBrowserProxyEndpoint?
    private var carried: AccountServerClient?
    private var opening: (client: AccountServerClient, task: Task<Void, Error>)?
    private var isClosed = false
    private let tabs = NSHashTable<RemoteBrowserAddressing>.weakObjects()
    private var synchronizing: Task<Void, Error>?
    private var compiled: [String: WKContentRuleList] = [:]

    init(identifier: UUID) {
        store = WKWebsiteDataStore(forIdentifier: identifier)
    }

    func add(_ tab: RemoteBrowserAddressing) { tabs.add(tab) }

    /// The server's hosts that any tab of this store reaches under their own names. The proxy is the
    /// store's, so every tab's rules have to know all of them.
    var proxiedNames: Set<String> {
        tabs.allObjects.reduce(into: []) { $0.formUnion($1.reach.proxiedNames) }
    }

    /// Points the store at a proxy over `client`, replacing one over a client that has been retired.
    func connect(through client: AccountServerClient) async throws {
        if carried === client { return }
        if let opening, opening.client === client {
            return try await opening.task.value
        }
        let previous = tunnel
        tunnel = nil
        endpoint = nil
        carried = nil
        let task = Task {
            await previous?.stop()
            let tunnel = AccountBrowserTunnel(server: client)
            let endpoint = try await tunnel.start()
            guard !isClosed else {
                await tunnel.stop()
                throw RemoteError.disconnected
            }
            self.tunnel = tunnel
            self.endpoint = endpoint
            try applyProxy()
            carried = client
        }
        opening = (client, task)
        defer { if opening?.client === client { opening = nil } }
        try await task.value
    }

    /// Puts the rules in every tab, and only then lets the proxy take a new name, so that no page
    /// can reach a name before it is barred from it. One at a time, so an older list never wins.
    func synchronize() async throws {
        let previous = synchronizing
        let task = Task {
            // The earlier caller is told of its own failure; this one does the work again.
            _ = await previous?.result
            let names = proxiedNames
            for tab in tabs.allObjects {
                try await tab.install(names) { try await compile($0) }
            }
            try applyProxy()
        }
        synchronizing = task
        try await task.value
    }

    private func compile(_ source: String) async throws -> WKContentRuleList {
        if let list = compiled[source] { return list }
        let digest = SHA256.hash(data: Data(source.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        guard let list = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "myterm-server-browser-" + digest, encodedContentRuleList: source
        ) else { throw RemoteError.invalidMessage }
        compiled[source] = list
        return list
    }

    private func applyProxy() throws {
        guard let endpoint else { return }
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { throw RemoteError.disconnected }
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        proxy.matchDomains = tabs.allObjects.reduce(
            into: Set([RemoteLoopback.loopbackSuffix, RemoteLoopback.localSuffix])
        ) { $0.formUnion($1.reach.matchDomains) }.sorted()
        // What the proxy takes is the server's, so there is nothing to fall back to.
        proxy.allowFailover = false
        proxy.applyCredential(username: endpoint.username, password: endpoint.password)
        store.proxyConfigurations = [proxy]
    }

    func close() {
        isClosed = true
        store.proxyConfigurations = []
        let tunnel = tunnel
        self.tunnel = nil
        endpoint = nil
        carried = nil
        Task { await tunnel?.stop() }
    }
}

/// What one tab of another server may open, and under which name WebKit opens it.
@MainActor
final class RemoteBrowserAddressing: BrowserAddressing {
    enum Failure: LocalizedError, Equatable {
        case file

        var errorDescription: String? { "A web page cannot open the server's files." }
    }

    let reach: RemoteTabReach
    private let route: RemoteBrowserRoute
    private let files: RemoteFileSchemeHandler
    private let client: RemoteBrowserSessions.Client
    private let release: @MainActor @Sendable () -> Void
    private weak var webView: WKWebView?
    /// The names the rules in the web view were made with; nil while it has none.
    private(set) var installed: Set<String>?

    init(route: RemoteBrowserRoute, files: RemoteFileSchemeHandler, scopeID: UUID,
         resolve: @escaping RemoteNameResolver = RemoteNames.system,
         client: @escaping RemoteBrowserSessions.Client,
         release: @escaping @MainActor @Sendable () -> Void) {
        self.route = route
        self.files = files
        self.client = client
        self.release = release
        reach = RemoteTabReach(scope: scopeID, fileScheme: RemoteFileSchemeHandler.scheme, resolve: resolve)
        route.add(self)
    }

    deinit {
        let release = release
        Task { @MainActor in release() }
    }

    func prepare(_ webView: WKWebView) async throws {
        self.webView = webView
        try await route.synchronize()
        try await route.connect(through: client())
    }

    fileprivate func install(
        _ names: Set<String>, compile: (String) async throws -> WKContentRuleList
    ) async throws {
        guard let webView, installed != names else { return }
        let rules = try await compile(reach.contentRules(alsoProxied: names))
        let content = webView.configuration.userContentController
        content.removeAllContentRuleLists()
        content.add(rules)
        content.removeAllUserScripts()
        content.addUserScript(WKUserScript(
            source: reach.pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        installed = names
    }

    func loadable(_ url: URL, from page: URL?, inFrame: Bool) async throws -> URL {
        switch url.scheme?.lowercased() {
        case "file", RemoteFileSchemeHandler.scheme:
            guard page == nil || page?.isFileURL == true else { throw Failure.file }
            guard url.isFileURL else { return url }
            guard let served = RemoteFileSchemeHandler.url(for: url) else { throw RemoteError.invalidMessage }
            // Only the app asks for a file with no page behind it, which is a person opening it.
            if page == nil { files.access.open(url.path) }
            return served
        default:
            let target: URL
            if let page {
                target = try await reach.follow(url, from: page, inFrame: inFrame)
            } else {
                target = await reach.open(url)
            }
            try await route.synchronize()
            return target
        }
    }

    func shown(_ url: URL) -> URL {
        if url.scheme == RemoteFileSchemeHandler.scheme {
            return RemoteFileSchemeHandler.fileURL(for: url) ?? url
        }
        return RemoteLoopback.realURL(url)
    }

    func certificateHost(for host: String) -> String? {
        RemoteLoopback.realHost(host)
    }
}

private extension AsyncThrowingStream where Element: Sendable, Failure == Error {
    /// A stream whose source has to be found first, by someone who may have to be waited for.
    static func deferred(
        _ source: @escaping @Sendable () async throws -> AsyncThrowingStream<Element, Error>
    ) -> Self {
        let (stream, continuation) = makeStream()
        let pump = Task {
            do {
                for try await element in try await source() { continuation.yield(element) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in pump.cancel() }
        return stream
    }
}
