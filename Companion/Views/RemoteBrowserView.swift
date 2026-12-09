import CryptoKit
import Darwin
import MyTermCore
import MyTermRemote
import Network
import Observation
import SwiftUI
import WebKit

@MainActor @Observable
final class NativeRemoteBrowser: NSObject, WKNavigationDelegate, WKUIDelegate {
    var webView: WKWebView?
    var address = ""
    var error: String? { didSet { isNetworkFailure = false } }
    @ObservationIgnored private var isNetworkFailure = false
    var loading = false
    var back = false
    var forward = false
    private(set) var artifactHost = UUID().uuidString.lowercased() + ".myterm-artifact.invalid"
    /// WebKit sends loopback and private IP addresses straight to the phone, bypassing the proxy,
    /// so a local tab reaches the Mac through this name instead. The Mac maps it back to the tab's
    /// own host. Derived from the tab and host rather than random per start: the phone's proxy can
    /// restart while the Mac keeps the tab's session, and the Mac only accepts the name it derives
    /// the same way.
    private(set) var virtualHost = ""
    private(set) var anchor: Anchor = .publicHost
    private var sourceFile: URL?
    private var observations: [NSKeyValueObservation] = []

    /// Called after each committed navigation so a sign-in made here reaches the Mac without waiting
    /// for the tab to close. Debounced by the view that owns this browser.
    var onNavigationCommitted: (() -> Void)?

    /// Which local network the tab's own Mac page lives on. A tab can only ever reach that one host.
    enum Anchor: Equatable {
        case publicHost
        case loopback(host: String)
        case address(host: String)

        var host: String? {
            switch self {
            case .publicHost: nil
            case .loopback(let host), .address(let host): host
            }
        }
    }

    enum HostKind: Equatable { case name, loopback, address }

    static let publicTabCopy = "Open localhost or IP addresses from a Mac browser pane first."
    static let httpsLoopbackCopy = "HTTPS localhost isn't supported from Companion; use http."
    static let httpsLocalCopy = "HTTPS local addresses aren't supported from Companion; use http."
    static let localFormCopy = "Companion can't submit this form to a local address."

    /// The first 32 hex characters of SHA-256 over "<scope>|<host>", where the scope is the browser
    /// profile's store ID, or the tab ID when the tab has none. Tabs sharing a profile then share one
    /// origin and one cookie set per host, and each host is its own origin. The Mac computes the same
    /// label.
    static func virtualHost(for anchor: Anchor, scopeID: UUID) -> String {
        switch anchor {
        case .publicHost: ""
        case .address(let host): virtualLabel(scopeID: scopeID, host: host) + ".myterm-local.invalid"
        case .loopback(let host): virtualLabel(scopeID: scopeID, host: host) + ".myterm-loopback.invalid"
        }
    }

    static func virtualLabel(scopeID: UUID, host: String) -> String {
        let input = Data("\(scopeID.uuidString.lowercased())|\(normalizedHost(host))".utf8)
        return String(SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    func setAnchor(_ url: URL?, scopeID: UUID) {
        anchor = Self.anchor(for: url)
        virtualHost = Self.virtualHost(for: anchor, scopeID: scopeID)
    }

    /// How this tab's cookies translate between the phone's virtual domain and the Mac's real one.
    var cookieMapper: BrowserCookieDomainMapper {
        BrowserCookieDomainMapper(anchorHost: anchor.host, virtualHost: anchor.host == nil ? nil : virtualHost)
    }

    func start(
        _ endpoint: RemoteBrowserProxyEndpoint,
        url: URL?,
        sourceFile: URL? = nil,
        anchor anchorURL: URL? = nil,
        scopeID: UUID = UUID(),
        dataStore: WKWebsiteDataStore
    ) async throws {
        self.sourceFile = sourceFile
        setAnchor(anchorURL, scopeID: scopeID)
        artifactHost = UUID().uuidString.lowercased() + ".myterm-artifact.invalid"
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { throw RemoteError.invalidMessage }
        let proxyEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        var proxy: ProxyConfiguration
        switch endpoint.protocolKind {
        case .httpConnect: proxy = ProxyConfiguration(httpCONNECTProxy: proxyEndpoint, tlsOptions: nil)
        case .socks5: proxy = ProxyConfiguration(socksv5Proxy: proxyEndpoint)
        }
        proxy.matchDomains = ["localhost", "127.0.0.1", "::1", ""]
        proxy.excludedDomains = []
        proxy.allowFailover = false
        proxy.applyCredential(username: endpoint.username, password: endpoint.password)
        error = nil
        // A persistent store reopened by identifier, not a fresh ephemeral one: this is what keeps the
        // cookies across reconnects and when leaving the tab.
        dataStore.proxyConfigurations = [proxy]
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.allowsAirPlayForMediaPlayback = false
        var filters = ["localhost\\.*[:/]", ".*\\.localhost\\.*[:/]", "\\["]
        // Legacy IPv4 accepts decimal, octal, and hexadecimal components, including mixed forms.
        for count in 1...4 {
            for mask in 0..<(1 << count) {
                let parts = (0..<count).map { index in
                    mask & (1 << index) == 0 ? "[0-9]+" : "0x[0-9a-f]+"
                }
                filters.append(parts.joined(separator: "\\.") + "\\.*[:/]")
            }
        }
        var encodedRules: [[String: Any]] = ["https?://", "wss?://"].flatMap { scheme in
            filters.map { host in
                ["trigger": ["url-filter": "^" + scheme + "([^/]*@)?" + host, "url-filter-is-case-sensitive": false],
                 "action": ["type": "block"]]
            }
        }
        encodedRules.append(["trigger": ["url-filter": "^file://"], "action": ["type": "block"]])
        let ruleData = try JSONSerialization.data(withJSONObject: encodedRules)
        guard let rules = String(data: ruleData, encoding: .utf8) else { throw RemoteError.invalidMessage }
        let contentRule: WKContentRuleList = try await withCheckedThrowingContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "myterm-native-local-block",
                encodedContentRuleList: rules) { list, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let list { continuation.resume(returning: list) }
                    else { continuation.resume(throwing: RemoteError.invalidMessage) }
                }
        }
        try Task.checkCancellation()
        configuration.userContentController.add(contentRule)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        observations = [view.observe(\.isLoading) { [weak self] view, _ in
            Task { @MainActor in if self?.webView === view { self?.loading = view.isLoading } }
        }, view.observe(\.canGoBack) { [weak self] view, _ in
            Task { @MainActor in if self?.webView === view { self?.back = view.canGoBack } }
        }, view.observe(\.canGoForward) { [weak self] view, _ in
            Task { @MainActor in if self?.webView === view { self?.forward = view.canGoForward } }
        }, view.observe(\.url) { [weak self] view, _ in
            Task { @MainActor in if self?.webView === view { self?.address = self?.displayURL(view.url)?.absoluteString ?? "" } }
        }]
        webView = view
        if let url {
            let destination = Self.remoteURL(url, source: sourceFile, artifactHost: artifactHost)
            address = destination.absoluteString
            load(destination)
        }
    }

    nonisolated static func normalizedHost(_ host: String) -> String {
        let dots = CharacterSet(charactersIn: ".")
        var value = host.lowercased().trimmingCharacters(in: dots)
        if value.hasPrefix("["), value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: dots)
        }
        return value
    }

    nonisolated static func hostKind(_ host: String) -> HostKind {
        let value = normalizedHost(host)
        if value == "localhost" || value.hasSuffix(".localhost") { return .loopback }
        if value.contains(":") {
            // Parsed rather than compared as text, so every spelling of ::1 is loopback.
            var address = in6_addr()
            guard value.withCString({ inet_pton(AF_INET6, $0, &address) }) == 1 else { return .address }
            let isLoopback = withUnsafeBytes(of: &address) { bytes in
                bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
            }
            return isLoopback ? .loopback : .address
        }
        var address = in_addr()
        guard value.withCString({ inet_aton($0, &address) }) == 1 else { return .name }
        // Any 127.x.x.x address is the device itself, whatever spelling inet_aton accepted.
        return UInt32(bigEndian: address.s_addr) >> 24 == 127 ? .loopback : .address
    }

    static func anchor(for url: URL?) -> Anchor {
        guard let url, !url.isFileURL, let host = url.host else { return .publicHost }
        let value = normalizedHost(host)
        switch hostKind(value) {
        case .name: return .publicHost
        case .loopback: return .loopback(host: value)
        case .address: return .address(host: value)
        }
    }

    /// The same Mac page under the name WebKit will proxy, keeping port, path, query and fragment.
    /// Nil when the URL can't be carried over.
    static func virtualURL(_ url: URL, virtualHost: String) -> URL? {
        guard url.scheme?.lowercased() == "http",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.host = virtualHost
        return components.url
    }

    /// Maps the virtual name back to the tab's own host.
    func displayURL(_ url: URL?) -> URL? {
        guard let url, let host = anchor.host, url.host == virtualHost,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.host = host.contains(":") ? "[" + host + "]" : host
        return components.url ?? url
    }

    static func remoteURL(_ url: URL, source: URL? = nil, artifactHost: String) -> URL {
        guard url.isFileURL else { return url }
        var components = URLComponents()
        components.scheme = "http"
        components.host = artifactHost
        let root = (source ?? url).deletingLastPathComponent().standardizedFileURL
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(root.path + "/") else { return url }
        components.path = String(path.dropFirst(root.path.count))
        components.query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.query
        components.fragment = url.fragment
        return components.url ?? url
    }

    static func blocksAddress(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        return hostKind(host) != .name
    }

    static func addressURL(_ value: String) -> URL? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let input = text.contains("://") ? text : "https://" + text
        guard let url = URL(string: input), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    func submit(connect: (URL) -> Void = { _ in }) {
        guard var url = Self.addressURL(address) else { error = "Enter an HTTP or HTTPS address."; return }
        // A bare "localhost:3000" defaults to https, which a Mac dev server almost never speaks.
        if !address.contains("://"), anchor.host != nil, Self.blocksAddress(url),
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.scheme = "http"
            url = components.url ?? url
        }
        guard checkHost(url) else { return }
        if webView == nil {
            error = nil
            connect(url)
        } else {
            load(url)
        }
    }

    func checkHost(_ url: URL) -> Bool {
        guard let host = url.host, Self.hostKind(host) != .name else { return true }
        switch anchor {
        case .publicHost:
            error = Self.publicTabCopy
        case .loopback(let anchorHost), .address(let anchorHost):
            // Exactly the pane's own host, any port: 127.0.0.1 is not localhost to this tab.
            guard Self.normalizedHost(host) == anchorHost else {
                error = "This tab can only reach \(anchorHost)."
                return false
            }
            if url.scheme?.lowercased() == "http" { return true }
            if case .loopback = anchor { error = Self.httpsLoopbackCopy } else { error = Self.httpsLocalCopy }
        }
        return false
    }

    /// True for the tab's own local host, which must be rewritten before WebKit sees it.
    private func routesThroughVirtualHost(_ url: URL) -> Bool {
        guard let host = url.host, let anchorHost = anchor.host else { return false }
        return Self.normalizedHost(host) == anchorHost
    }

    /// Any local host, or this tab's own virtual name.
    private func isLocalDestination(_ url: URL) -> Bool {
        guard let host = url.host else { return false }
        return host == virtualHost || Self.hostKind(host) != .name
    }

    private func load(_ url: URL) {
        if let request = loadRequest(for: url) { webView?.load(request) }
    }

    /// Checks the address and builds what WebKit should load, with a local host under its virtual
    /// name. Sets the error and returns nil when the tab may not load it.
    private func loadRequest(for url: URL) -> URLRequest? {
        guard Self.addressURL(url.absoluteString) != nil else { error = "Unsupported address type."; return nil }
        guard checkHost(url) else { return nil }
        error = nil
        var destination = url
        if routesThroughVirtualHost(url) {
            guard let rewritten = Self.virtualURL(url, virtualHost: virtualHost) else {
                error = Self.httpsLoopbackCopy
                return nil
            }
            destination = rewritten
        }
        address = url.absoluteString
        return URLRequest(url: destination)
    }

    /// What a new-window navigation (target=_blank, window.open) should load in this web view. A
    /// new-window load is always a GET, so a form post to a local host would silently become a
    /// different request and is refused instead. Nil means nothing is loaded.
    func newWindowRequest(_ request: URLRequest, hasTargetFrame: Bool) -> URLRequest? {
        guard !hasTargetFrame, let url = request.url else { return nil }
        if request.httpMethod?.uppercased() != "GET", isLocalDestination(url) {
            error = Self.localFormCopy
            return nil
        }
        return loadRequest(for: url)
    }

    func stop() {
        webView?.stopLoading()
        observations.removeAll()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = action.request.url, url.isFileURL {
            let remote = Self.remoteURL(url, source: sourceFile, artifactHost: artifactHost)
            if !remote.isFileURL { load(remote) }
            else { error = "This file is outside the shared artifact folder." }
            decisionHandler(.cancel)
            return
        }
        guard let url = action.request.url,
              Self.addressURL(url.absoluteString) != nil || url.absoluteString == "about:blank" else {
            error = "This link uses an unsupported address type."
            decisionHandler(.cancel)
            return
        }
        if routesThroughVirtualHost(url) {
            // Navigating the web view in place would send it to the phone's own loopback, so the
            // request is cancelled and reissued under the virtual name.
            if action.targetFrame?.isMainFrame == false {
                decisionHandler(.cancel)
                return
            }
            if action.request.httpMethod?.uppercased() != "GET" {
                error = Self.localFormCopy
            } else {
                load(url)
            }
            decisionHandler(.cancel)
            return
        }
        guard checkHost(url) else {
            decisionHandler(.cancel)
            return
        }
        if action.targetFrame?.isMainFrame == true { error = nil }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let request = newWindowRequest(action.request, hasTargetFrame: action.targetFrame != nil) {
            self.webView?.load(request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard self.webView === webView else { return }
        error = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard self.webView === webView else { return }
        if isNetworkFailure { error = nil }
        onNavigationCommitted?()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard self.webView === webView else { return }
        report(error)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard self.webView === webView else { return }
        report(error)
    }
    private func report(_ failure: Error) {
        guard (failure as NSError).code != NSURLErrorCancelled else { return }
        loading = false
        error = failure.localizedDescription
        isNetworkFailure = true
    }
}

private struct NativeBrowserSurface: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct RemoteBrowserView: View {
    let scene: SceneModel
    let route: BrowserRoute
    /// Sits at the end of the address row rather than over the page, where it would cover content.
    ///
    /// Erased rather than generic so the pure helpers on this type stay callable without naming
    /// an accessory that has nothing to do with them.
    var accessory: () -> AnyView = { AnyView(EmptyView()) }
    @State private var native = NativeRemoteBrowser()
    @State private var contextCapture: CompanionBrowserCapture?
    @State private var contextComposer: TerminalRoute?
    @State private var isCapturingContext = false
    @FocusState private var isEditingAddress: Bool
    @State private var generation = UUID()
    @State private var proxyOwner: UUID?
    @State private var retryID = UUID()
    @State private var replacementURL: URL?
    @State private var storeIdentifier: UUID?
    @State private var cookiePushTask: Task<Void, Never>?
    /// What the Mac is already known to hold, so a push carries only what changed here.
    @State private var syncedCookies: Set<RemoteBrowserCookie> = []
    /// Identifies this web view as the store's holder. The route cannot: the same tab can be open in
    /// two scenes, and both would claim the same route.
    @State private var storeOwner = UUID()

    private func captureContext() async {
        isCapturingContext = true
        defer { isCapturingContext = false }
        var notes: [String] = []
        guard let webView = native.webView else {
            native.error = "Wait for the browser to connect before capturing context."
            return
        }
        let capturedURL = webView.url
        let capturedAddress = native.displayURL(capturedURL)
        var selected = ""
        do {
            selected = (try await webView.evaluateJavaScript("String(window.getSelection() || '').slice(0, 16000)")) as? String ?? ""
        } catch { notes.append("Selected text could not be captured from this page.") }
        var screenshot: Data?
        do { screenshot = try await webView.takeSnapshot(configuration: nil).pngData() }
        catch { notes.append("Screenshot unavailable: " + error.localizedDescription) }
        guard native.webView === webView, webView.url == capturedURL else {
            native.error = "The page changed while capturing. Capture it again."
            return
        }
        guard let sourceURL = Self.captureSourceURL(capturedAddress, source: route.url,
                                                     artifactHost: native.artifactHost) else {
            native.error = "The current page URL could not be captured safely. Reload the page and capture it again."
            return
        }
        contextCapture = CompanionBrowserCapture(url: sourceURL.absoluteString,
            title: webView.title ?? route.title, selectedText: selected,
            screenshot: screenshot, notes: notes)
    }

    var body: some View {
        @Bindable var native = native
        VStack(spacing: 0) {
            browserToolbar(address: $native.address, submit: {
                native.submit { url in
                    replacementURL = url
                    retryID = UUID()
                }
            }) {
                Button("Back", systemImage: "chevron.left") { native.webView?.goBack() }
                    .labelStyle(.iconOnly).disabled(!native.back)
                Button("Forward", systemImage: "chevron.right") { native.webView?.goForward() }
                    .labelStyle(.iconOnly).disabled(!native.forward)
            } actions: {
                Button(native.loading ? "Stop" : "Reload", systemImage: native.loading ? "xmark" : "arrow.clockwise") {
                    if native.loading { native.webView?.stopLoading() }
                    // With no web view there is nothing to reload: this tab was stood down so
                    // another could take the profile's session, and getting it back means
                    // reconnecting the proxy rather than reloading a view that is gone.
                    else if native.webView == nil { retryID = UUID() }
                    else { native.webView?.reload() }
                }
                .labelStyle(.iconOnly)
                tabControls
            }
            if native.loading { ProgressView().progressViewStyle(.linear) }
            if let error = native.error {
                errorLabel(error)
            }
            if let webView = native.webView { NativeBrowserSurface(webView: webView) }
            else if native.error != nil {
                ContentUnavailableView {
                    Label("Browser unavailable", systemImage: "network.slash")
                } actions: {
                    Button("Reload") { retryID = UUID() }
                        .buttonStyle(.bordered)
                }
            } else { ProgressView("Connecting browser").frame(maxWidth: .infinity, maxHeight: .infinity) }
        }.buttonStyle(.plain)
        .sheet(item: $contextCapture, onDismiss: {
            if let destination = contextComposer {
                contextComposer = nil
                scene.sheet = .terminalComposer(destination)
            }
        }) { capture in
            BrowserContextHandoffView(scene: scene, browser: route, capture: capture) { contextComposer = $0 }
        }
        // A reconnect retires the old proxy, even if SwiftUI retained this view.
        .task(id: "\(retryID)|\(scene.connectionID?.uuidString ?? "none")") {
            await startProxy()
        }
        .onDisappear {
            generation = UUID()
            cookiePushTask?.cancel()
            cookiePushTask = nil
            native.onNavigationCommitted = nil
            let hadNativeSession = native.webView != nil
            let identifier = storeIdentifier
            let owner = proxyOwner
            proxyOwner = nil
            storeIdentifier = nil
            let storeHolder = storeOwner
            // The web view goes now rather than behind the cookie round trip. Cookies already set
            // live in the data store, which outlives the view, so they are still readable after this.
            native.stop()
            Task { @MainActor in
                if hadNativeSession { await pushCookies(identifier: identifier) }
                if let identifier {
                    scene.browserProfileStores.release(identifier: identifier, owner: storeHolder)
                }
            }
            Task {
                if let owner { await scene.closeBrowserProxy(route, owner: owner) }
            }
        }
    }

    /// Another web view wants the shared data store. Flush first so nothing signed in here is lost,
    /// then stop: only one live view can use the store, because the loopback proxy is configured on
    /// the store rather than the view.
    private func standDownFromStore() async {
        cookiePushTask?.cancel()
        cookiePushTask = nil
        native.onNavigationCommitted = nil
        if native.webView != nil { await pushCookies() }
        native.stop()
        native.error = "Another browser tab for this workspace took over the shared session. Reload to use it here."
    }

    /// Brings both jars into line at the start of a session, including deletions in either direction.
    private func reconcileCookies(
        identifier: UUID,
        profileStoreID: UUID,
        store: WKWebsiteDataStore
    ) async {
        let jar = CompanionBrowserCookies(dataStore: store)
        let mapper = native.cookieMapper
        let local = mapper.macCookies(await jar.all())
        let pull = await scene.pullBrowserCookies(route, profileStoreID: profileStoreID)
        let stores = scene.browserProfileStores

        guard pull.isComplete else {
            // A truncated pull cannot say what the Mac no longer has, so nothing is deleted and the
            // baseline is left alone. Applying what did arrive is still safe, since that only adds,
            // and the next session reconciles properly.
            await jar.apply(mapper.phoneCookies(pull.cookies))
            await DiagnosticsLog.shared.record(
                category: "browser", "cookie pull incomplete",
                detail: "applied=\(pull.cookies.count) without reconciling")
            return
        }

        // Also drops anything on a reserved domain, which the Mac should never send.
        let remote = mapper.macCookies(pull.cookies)
        let plan = BrowserCookieReconciler.plan(
            local: local, remote: remote,
            baseline: mapper.inScope(baseline: stores.baseline(identifier: identifier)))

        await jar.remove(mapper.phoneKeys(plan.deleteLocally))
        await jar.apply(mapper.phoneCookies(plan.applyLocally))
        syncedCookies = plan.synced
        stores.setBaseline(
            mapper.merged(baseline: plan.baseline, keeping: stores.baseline(identifier: identifier)),
            identifier: identifier)

        if !plan.push.isEmpty {
            await scene.pushBrowserCookies(
                route, profileStoreID: profileStoreID, cookies: plan.push)
        }
    }

    /// Coalesces the pushes a page can trigger in quick succession into one, so a site that redirects
    /// a few times on sign-in sends a single round of cookies.
    private func schedulePush() {
        cookiePushTask?.cancel()
        cookiePushTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            await pushCookies()
        }
    }

    /// Sends what changed here and what was deleted here. Pushing the whole jar each time would hand
    /// the Mac its own cookies straight back and, under last-writer-wins, keep overwriting anything it
    /// changed in between.
    private func pushCookies(identifier explicit: UUID? = nil) async {
        guard let identifier = explicit ?? storeIdentifier,
              let profileStoreID = scene.browserProfileStoreID(route),
              let store = scene.browserProfileStores.store(identifier: identifier) else { return }
        let stores = scene.browserProfileStores
        let mapper = native.cookieMapper
        let current = mapper.macCookies(await CompanionBrowserCookies(dataStore: store).all())
        let outcome = BrowserCookieReconciler.push(
            current: current, synced: syncedCookies,
            baseline: mapper.inScope(baseline: stores.baseline(identifier: identifier)))
        guard !outcome.changed.isEmpty || !outcome.removed.isEmpty else { return }

        let accepted = await scene.pushBrowserCookies(
            route, profileStoreID: profileStoreID,
            cookies: outcome.changed, removed: outcome.removed)
        // Only record the new agreed state if the Mac took the lot; a partial push retries in full.
        guard accepted == outcome.changed.count else { return }
        syncedCookies = Set(current)
        stores.setBaseline(
            mapper.merged(baseline: Set(current.map(\.sortKey)), keeping: stores.baseline(identifier: identifier)),
            identifier: identifier)
    }

    private func releaseStore() {
        guard let identifier = storeIdentifier else { return }
        scene.browserProfileStores.release(identifier: identifier, owner: storeOwner)
    }

    private func addressField(_ binding: Binding<String>, submit: @escaping () -> Void) -> some View {
        TextField("Address", text: binding)
            .focused($isEditingAddress)
            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            .submitLabel(.go).onSubmit(submit).accessibilityIdentifier("remote-browser-address")
    }

    private func browserToolbar<History: View, Actions: View>(
        address: Binding<String>, submit: @escaping () -> Void,
        @ViewBuilder history: () -> History, @ViewBuilder actions: () -> Actions
    ) -> some View {
        BrowserToolbarLayout {
            HStack { history() }
            addressField(address, submit: submit)
            HStack { actions() }
        }
        .padding(8)
    }

    private var tabControls: some View {
        Group {
            Button("Capture browser context", systemImage: "camera.viewfinder") {
                Task { await captureContext() }
            }
            .labelStyle(.iconOnly)
            .disabled(isCapturingContext || native.webView?.url == nil)
            .accessibilityIdentifier("capture-browser-context")
            accessory()
        }
    }

    private func errorLabel(_ value: String) -> some View {
        Label(value, systemImage: "exclamationmark.circle")
            .font(.caption)
            .foregroundStyle(Color(uiColor: .label))
            .padding(8)
    }

    /// Captures require a real source URL. The private artifact transport address is never context
    /// for an agent, including when a source mapping is missing or navigation reaches another host.
    static func captureSourceURL(_ url: URL?, source: URL?, artifactHost: String) -> URL? {
        guard let resolved = sourceURL(url, source: source, artifactHost: artifactHost) else { return nil }
        let host = resolved.host?.lowercased() ?? ""
        guard host != "myterm-artifact.invalid", !host.hasSuffix(".myterm-artifact.invalid"),
              host != "myterm-loopback.invalid", !host.hasSuffix(".myterm-loopback.invalid"),
              host != "myterm-local.invalid", !host.hasSuffix(".myterm-local.invalid") else { return nil }
        return resolved
    }

    private static func sourceURL(_ url: URL?, source: URL?, artifactHost: String) -> URL? {
        guard let url, url.host == artifactHost else { return url }
        guard let source, source.isFileURL else { return nil }
        let root = source.deletingLastPathComponent().standardizedFileURL
        let relative = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let result = root.appendingPathComponent(relative).standardizedFileURL
        guard result.path.hasPrefix(root.path + "/") else { return nil }
        var components = URLComponents(url: result, resolvingAgainstBaseURL: false)
        components?.query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.query
        components?.fragment = url.fragment
        return components?.url
    }

    private func startProxy() async {
        let token = UUID()
        generation = token
        cookiePushTask?.cancel()
        cookiePushTask = nil
        native.onNavigationCommitted = nil
        let hadNativeSession = native.webView != nil
        native.stop()
        if hadNativeSession { await pushCookies() }
        releaseStore()
        storeIdentifier = nil
        let previousOwner = proxyOwner
        proxyOwner = nil
        if let previousOwner { await scene.closeBrowserProxy(route, owner: previousOwner) }
        guard generation == token, !Task.isCancelled else { return }
        let destination = replacementURL ?? route.url
        native.setAnchor(route.url, scopeID: scene.browserProfileStoreID(route) ?? route.tabID)
        if let destination, !native.checkHost(destination) {
            // Acquiring the shared profile would displace a working tab in another window.
            native.address = destination.absoluteString
            return
        }
        do {
            proxyOwner = token
            let endpoint = try await scene.openBrowserProxy(route, owner: token)
            guard generation == token, !Task.isCancelled else {
                await scene.closeBrowserProxy(route, owner: token)
                return
            }
            let profileStoreID = scene.browserProfileStoreID(route)
            let identifier = BrowserProfileStores.identifier(
                hostID: route.hostID, profileStoreID: profileStoreID, workspaceID: route.workspaceID
            )
            storeIdentifier = identifier
            let owner = storeOwner
            // Awaits any previous holder's final push, so its sign-ins are on the Mac before the
            // snapshot below lands on top of them.
            let store = await scene.browserProfileStores.acquire(
                identifier: identifier, owner: owner, hostID: route.hostID
            ) { @MainActor in await standDownFromStore() }
            guard generation == token, !Task.isCancelled else {
                scene.browserProfileStores.release(identifier: identifier, owner: owner)
                await scene.closeBrowserProxy(route, owner: token)
                return
            }
            if let profileStoreID {
                await reconcileCookies(
                    identifier: identifier, profileStoreID: profileStoreID, store: store)
                guard generation == token, !Task.isCancelled else {
                    scene.browserProfileStores.release(identifier: identifier, owner: owner)
                    await scene.closeBrowserProxy(route, owner: token)
                    return
                }
            }
            native.onNavigationCommitted = { schedulePush() }
            try await native.start(endpoint, url: destination,
                                   sourceFile: route.url, anchor: route.url, scopeID: scene.browserProfileStoreID(route) ?? route.tabID,
                                   dataStore: store)
        } catch is CancellationError { return }
        catch {
            guard generation == token else { return }
            native.error = error.localizedDescription
        }
    }
}

/// Keep the same address field and focus binding while the toolbar reflows.
private struct BrowserToolbarLayout: Layout {
    private let spacing: CGFloat = 8
    private let minimumAddressWidth: CGFloat = 100

    private func metrics(
        for subviews: Subviews, width proposedWidth: CGFloat?
    ) -> (width: CGFloat, history: CGSize, address: CGSize, actions: CGSize, stacked: Bool) {
        let history = subviews[0].sizeThatFits(.unspecified)
        let actions = subviews[2].sizeThatFits(.unspecified)
        let sideWidth = history.width + actions.width + 2 * spacing
        let width = proposedWidth.flatMap { $0.isFinite ? $0 : nil } ?? sideWidth + minimumAddressWidth
        let stacked = width < sideWidth + minimumAddressWidth
        let address = subviews[1].sizeThatFits(
            ProposedViewSize(width: stacked ? width : width - sideWidth, height: nil)
        )
        return (width, history, address, actions, stacked)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let layout = metrics(for: subviews, width: proposal.width)
        let controlHeight = max(layout.history.height, layout.actions.height)
        return CGSize(
            width: layout.width,
            height: layout.stacked
                ? layout.address.height + spacing + controlHeight
                : max(layout.address.height, controlHeight)
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = metrics(for: subviews, width: bounds.width)
        let centerY = layout.stacked
            ? bounds.minY + layout.address.height + spacing + max(layout.history.height, layout.actions.height) / 2
            : bounds.midY
        subviews[0].place(at: CGPoint(x: bounds.minX, y: centerY), anchor: .leading, proposal: .unspecified)
        subviews[1].place(
            at: CGPoint(x: layout.stacked ? bounds.minX : bounds.minX + layout.history.width + spacing,
                        y: layout.stacked ? bounds.minY + layout.address.height / 2 : centerY),
            anchor: .leading, proposal: ProposedViewSize(layout.address)
        )
        subviews[2].place(at: CGPoint(x: bounds.maxX, y: centerY), anchor: .trailing, proposal: .unspecified)
    }
}
