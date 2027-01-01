import Foundation
import Network
import Testing
import WebKit
@testable import MyTermRemote

private actor ProxyTraffic {
    private(set) var hosts: [UUID: String] = [:]
    private(set) var first: [String: Data] = [:]
    func opened(_ id: UUID, _ host: String) { hosts[id] = host }
    func received(_ id: UUID, _ bytes: Data) {
        guard let host = hosts[id] else { return }
        if first[host] == nil { first[host] = bytes }
    }
    var asked: Set<String> { Set(hosts.values) }
}

/// A web view set up as a client sets one up for a tab, with everything its proxy takes recorded.
@MainActor private struct Browser {
    let traffic: ProxyTraffic
    let proxy: RemoteBrowserProxy
    let view: WKWebView

    /// - Parameter storeNames: what other tabs of the same data store have the proxy take.
    /// - Parameter embedded: someone else's page, served at `embedded://page/` for a frame to show.
    static func make(_ tab: RemoteTabReach, storeNames: Set<String> = [],
                     embedded: String? = nil) async throws -> Browser {
        let traffic = ProxyTraffic()
        let box = ProxyBox()
        let proxy = RemoteBrowserProxy(send: { parameters in
            switch parameters.action {
            case .open:
                guard let host = parameters.host else { return }
                await traffic.opened(parameters.streamID, host)
                try await box.proxy?.receive(.init(streamID: parameters.streamID, action: .opened))
            case .data: await traffic.received(parameters.streamID, parameters.bytes)
            default: break
            }
        })
        box.proxy = proxy
        let endpoint = try await proxy.start()
        let store = WKWebsiteDataStore.nonPersistent()
        let port = try #require(NWEndpoint.Port(rawValue: endpoint.port))
        var through = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
        through.matchDomains = tab.matchDomains + storeNames.sorted()
        through.allowFailover = false
        through.applyCredential(username: endpoint.username, password: endpoint.password)
        store.proxyConfigurations = [through]
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let rules: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            do {
                WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: "myterm-tab-reach-test-\(UUID())", encodedContentRuleList: try tab.contentRules(alsoProxied: storeNames)
                ) { list, error in
                    if let list { continuation.resume(returning: list) }
                    else { continuation.resume(throwing: error ?? RemoteError.invalidMessage) }
                }
            } catch { continuation.resume(throwing: error) }
        }
        configuration.userContentController.add(rules)
        if let embedded {
            configuration.setURLSchemeHandler(EmbeddedPage(html: embedded), forURLScheme: "embedded")
        }
        return Browser(traffic: traffic, proxy: proxy, view: WKWebView(frame: .zero, configuration: configuration))
    }

    private init(traffic: ProxyTraffic, proxy: RemoteBrowserProxy, view: WKWebView) {
        self.traffic = traffic
        self.proxy = proxy
        self.view = view
    }

    func asked(within time: Duration, until hosts: Set<String> = []) async throws -> Set<String> {
        let end = ContinuousClock.now + time
        while ContinuousClock.now < end {
            if !hosts.isEmpty, await traffic.asked.isSuperset(of: hosts) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        return await traffic.asked
    }
}

private final class ProxyBox: @unchecked Sendable {
    var proxy: RemoteBrowserProxy?
}

private final class EmbeddedPage: NSObject, WKURLSchemeHandler {
    private let html: String
    init(html: String) { self.html = html }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let tabURL = task.request.url else { return }
        task.didReceive(URLResponse(url: tabURL, mimeType: "text/html", expectedContentLength: -1, textEncodingName: "utf-8"))
        task.didReceive(Data(html.utf8))
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// Asks about each page a frame wants, as a client's tab does.
@MainActor private final class FrameGuard: NSObject, WKNavigationDelegate {
    let tab: RemoteTabReach
    init(_ tab: RemoteTabReach) { self.tab = tab }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame == false, let tabURL = action.request.url, tabURL.scheme == "http" else {
            return .allow
        }
        let target = try? await tab.follow(tabURL, from: action.sourceFrame.request.url, inFrame: true)
        return target == tabURL ? .allow : .cancel
    }
}

struct RemoteTabReachOfflineTests {
    @MainActor @Test func webKitKeepsAPageEmbeddedInAServersPageOut() async throws {
        let tab = RemoteTabReach(scope: tabScope, resolve: tabNetwork)
        _ = await tab.open(tabURL("http://nas/"))
        let made = RemoteLoopback.virtualHost(for: "localhost", scope: tabScope)
        let browser = try await Browser.make(tab, embedded: """
            <title>embedded</title><img src="http://nas/a"><img src="http://\(made)/a"><iframe src="http://\(made)/n"></iframe>
            <script>
            new WebSocket('ws://\(made)/s'); fetch('http://nas/f', {mode: 'no-cors'})
            const inner = document.body.appendChild(document.createElement('iframe'))
            inner.contentDocument.body.appendChild(inner.contentDocument.createElement('img')).src = 'http://nas/inner'
            setTimeout(() => window.parent.postMessage('ran', '*'), 500)
            </script>
            """)
        let frames = FrameGuard(tab)
        browser.view.navigationDelegate = frames
        browser.view.loadHTMLString("""
            <script>addEventListener('message', event => document.title = event.data)</script>
            <iframe src="embedded://page/"></iframe>
            """, baseURL: tabURL("http://\(made)/"))
        for _ in 0..<200 where browser.view.title != "ran" { try await Task.sleep(for: .milliseconds(50)) }
        #expect(browser.view.title == "ran")
        #expect(try await browser.asked(within: .seconds(2)).isEmpty)
        // The page around it still reaches the server.
        _ = try await browser.view.evaluateJavaScript("""
            new Image().src = 'http://nas/own'
            document.body.appendChild(document.createElement('iframe')).src = 'http://\(made)/own'; 1
            """)
        #expect(try await browser.asked(within: .seconds(8), until: ["nas", made]) == ["nas", made])
        browser.view.navigationDelegate = nil
        await browser.proxy.stop()
    }

    @MainActor @Test func webKitKeepsAPublicPageOutAndSendsTheRealName() async throws {
        let tab = RemoteTabReach(scope: tabScope, resolve: tabNetwork)
        _ = await tab.open(tabURL("https://intranet.corp.example/"))
        _ = await tab.open(tabURL("http://nas/"))
        let made = RemoteLoopback.virtualHost(for: "localhost", scope: tabScope)
        let reaching = """
            <img src="http://intranet.corp.example/a"><img src="http://nas/a"><img src="http://\(made)/a">
            <script>new WebSocket('ws://\(made)/s'); fetch('http://nas/f', {mode: 'no-cors'});</script>
            """

        let outside = try await Browser.make(tab)
        outside.view.loadHTMLString(reaching, baseURL: tabURL("http://public.example/"))
        #expect(try await outside.asked(within: .seconds(3)).isEmpty)
        await outside.proxy.stop()

        let inside = try await Browser.make(tab)
        inside.view.loadHTMLString(reaching, baseURL: tabURL("http://\(made)/"))
        let all: Set = ["intranet.corp.example", "nas", made]
        #expect(try await inside.asked(within: .seconds(8), until: all).isSuperset(of: all))
        await inside.proxy.stop()

        // A tab that opened none of these, sharing a data store with one that did.
        let neighbour = RemoteTabReach(scope: tabScope, resolve: tabNetwork)
        let beside = try await Browser.make(neighbour, storeNames: tab.proxiedNames)
        beside.view.loadHTMLString(reaching, baseURL: tabURL("http://public.example/"))
        #expect(try await beside.asked(within: .seconds(3)).isEmpty)
        await beside.proxy.stop()

        let secure = try await Browser.make(tab)
        secure.view.load(URLRequest(url: tabURL("https://intranet.corp.example/")))
        var hello: Data?
        for _ in 0..<100 where hello == nil {
            try await Task.sleep(for: .milliseconds(50))
            hello = await secure.traffic.first["intranet.corp.example"]
        }
        // The name in a TLS ClientHello is in the clear.
        #expect(try #require(hello).range(of: Data("intranet.corp.example".utf8)) != nil)
        await secure.proxy.stop()
    }
}
