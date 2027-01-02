import CryptoKit
import MyTermCore
import MyTermRemote
import MyTermBrowserSync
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
    @ObservationIgnored private var refusedCertificateHost: String?
    var loading = false
    var back = false
    var forward = false
    /// What this tab may reach on its server's network, decided the same way on the Mac.
    @ObservationIgnored private(set) var reach: RemoteTabReach?
    @ObservationIgnored private let resolve: RemoteNameResolver
    @ObservationIgnored private var proxy: ProxyConfiguration?
    /// The named hosts the web view's proxy and rules were last set up for.
    @ObservationIgnored private var installedNames: Set<String>?
    /// Serves the tab its server's files.
    @ObservationIgnored private(set) var files: RemoteFileSchemeHandler?
    /// A file this app has just told the web view to load.
    @ObservationIgnored private var loadedFile: URL?
    private var observations: [NSKeyValueObservation] = []

    static var publicTabCopy: String { RemoteTabReach.Refusal.publicPage.localizedDescription }
    static let localFormCopy = "Companion can't submit this form to a local address."

    init(resolve: @escaping RemoteNameResolver = RemoteNames.system) {
        self.resolve = resolve
        super.init()
    }

    /// `scope` is the browser profile's store ID, or the tab ID when the tab has none, so that tabs
    /// sharing a profile share one origin and one cookie set per host.
    func prepare(scopeID: UUID) {
        reach = RemoteTabReach(scope: scopeID, fileScheme: RemoteFileSchemeHandler.scheme, resolve: resolve)
        installedNames = nil
    }

    func start(
        _ endpoint: RemoteBrowserProxyEndpoint,
        url: URL?,
        scopeID: UUID = UUID(),
        dataStore: WKWebsiteDataStore,
        readFile: @escaping RemoteFileSchemeHandler.Read
    ) async throws {
        prepare(scopeID: scopeID)
        guard let port = NWEndpoint.Port(rawValue: endpoint.port) else { throw RemoteError.invalidMessage }
        let proxyEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        var proxy: ProxyConfiguration
        switch endpoint.protocolKind {
        case .httpConnect: proxy = ProxyConfiguration(httpCONNECTProxy: proxyEndpoint, tlsOptions: nil)
        case .socks5: proxy = ProxyConfiguration(socksv5Proxy: proxyEndpoint)
        }
        proxy.excludedDomains = []
        proxy.allowFailover = false
        proxy.applyCredential(username: endpoint.username, password: endpoint.password)
        self.proxy = proxy
        error = nil
        // A persistent store reopened by identifier, not a fresh ephemeral one: this is what keeps the
        // cookies across reconnects and when leaving the tab.
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.allowsAirPlayForMediaPlayback = false
        let files = RemoteFileSchemeHandler(read: readFile)
        configuration.setURLSchemeHandler(files, forURLScheme: RemoteFileSchemeHandler.scheme)
        self.files = files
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
        // Nothing loads before the proxy and the rules are in place.
        do {
            try await installReach()
            try Task.checkCancellation()
        } catch {
            if webView === view { stop() }
            throw error
        }
        if let url {
            address = url.absoluteString
            await open(url)
        }
    }

    /// Opens an address the person asked for: typed, tapped in a pane, or saved on the tab.
    func open(_ url: URL) async {
        if url.isFileURL {
            guard let served = RemoteFileSchemeHandler.url(for: url) else { error = "Unsupported address type."; return }
            files?.access.open(url.path)
            await show(served, as: url)
            return
        }
        guard Self.addressURL(url.absoluteString) != nil else { error = "Unsupported address type."; return }
        guard let reach else { return }
        await show(await reach.open(url), as: url)
    }

    /// What a page's own request should load. nil when it may not, with the reason in `error`.
    func followed(_ url: URL, from page: URL?, inFrame: Bool = false) async -> URL? {
        if url.isFileURL || url.scheme == RemoteFileSchemeHandler.scheme {
            // Only one of the server's own files may lead to another, and never outside its folder.
            guard page?.scheme == RemoteFileSchemeHandler.scheme else {
                error = "A web page can't open a file on the server."
                return nil
            }
            return url.isFileURL ? RemoteFileSchemeHandler.url(for: url) : url
        }
        guard Self.addressURL(url.absoluteString) != nil else { error = "Unsupported address type."; return nil }
        guard let reach else { return nil }
        do {
            return try await reach.follow(url, from: page, inFrame: inFrame)
        } catch {
            // The page around a frame is fine, and is what the tab is about.
            if !inFrame { self.error = error.localizedDescription }
            return nil
        }
    }

    private func show(_ target: URL, as url: URL) async {
        guard await applyReach() else { return }
        error = nil
        address = RemoteLoopback.realURL(url).absoluteString
        loadedFile = target.scheme == RemoteFileSchemeHandler.scheme ? target : nil
        webView?.load(URLRequest(url: target))
    }

    private func applyReach() async -> Bool {
        do {
            try await installReach()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    /// Puts the proxy's host list, the content rules and the page script in step with the hosts the
    /// tab has been opened for.
    private func installReach() async throws {
        guard let reach, let view = webView, var proxy, installedNames != reach.proxiedNames else { return }
        let names = reach.proxiedNames
        proxy.matchDomains = reach.matchDomains
        view.configuration.websiteDataStore.proxyConfigurations = [proxy]
        let list = try await Self.ruleList(reach.contentRules)
        let content = view.configuration.userContentController
        content.removeAllContentRuleLists()
        content.add(list)
        content.removeAllUserScripts()
        content.addUserScript(WKUserScript(source: reach.pageScript, injectionTime: .atDocumentStart,
                                           forMainFrameOnly: false))
        installedNames = names
    }

    private static func ruleList(_ base: String) async throws -> WKContentRuleList {
        guard var rules = try JSONSerialization.jsonObject(with: Data(base.utf8)) as? [[String: Any]] else {
            throw RemoteError.invalidMessage
        }
        rules.append(["trigger": ["url-filter": "^file://"], "action": ["type": "block"]])
        let data = try JSONSerialization.data(withJSONObject: rules, options: .sortedKeys)
        guard let encoded = String(data: data, encoding: .utf8) else { throw RemoteError.invalidMessage }
        // Named for its contents, so tabs compiling at once cannot take each other's rules.
        let digest = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
        return try await withCheckedThrowingContinuation { continuation in
            WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "myterm-tab-" + digest,
                encodedContentRuleList: encoded) { list, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let list { continuation.resume(returning: list) }
                    else { continuation.resume(throwing: RemoteError.invalidMessage) }
                }
        }
    }

    /// The address as a person knows it.
    func displayURL(_ url: URL?) -> URL? {
        guard let url else { return nil }
        if url.scheme == RemoteFileSchemeHandler.scheme { return RemoteFileSchemeHandler.fileURL(for: url) }
        return RemoteLoopback.realURL(url)
    }

    static func blocksAddress(_ url: URL) -> Bool {
        url.host(percentEncoded: false).map(RemoteLoopback.isOnServer) ?? false
    }

    static func addressURL(_ value: String) -> URL? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let input = text.contains("://") ? text : "https://" + text
        guard let url = URL(string: input), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    /// - Parameter typed: told the address the person asked for, so the shared tab can keep it.
    func submit(connect: (URL) -> Void = { _ in }, typed: (URL) -> Void = { _ in }) {
        let file = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isFileURL ? $0 : nil }
        guard var url = file ?? Self.addressURL(address) else {
            error = "Enter an HTTP, HTTPS or file address."
            return
        }
        // A bare "localhost:3000" defaults to https, which a local dev server almost never speaks.
        if !address.contains("://"), Self.blocksAddress(url),
           var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.scheme = "http"
            url = components.url ?? url
        }
        typed(url)
        if webView == nil {
            error = nil
            connect(url)
        } else {
            Task { await open(url) }
        }
    }

    private func isLocalDestination(_ url: URL) -> Bool {
        guard let host = url.host(percentEncoded: false) else { return false }
        return RemoteLoopback.isVirtual(host) || RemoteLoopback.isOnServer(host)
    }

    /// What a new-window navigation (target=_blank, window.open) should load in this web view. A
    /// new-window load is always a GET, so a form post to a local host would silently become a
    /// different request and is refused instead. Nil means nothing is loaded.
    func newWindowRequest(_ request: URLRequest, hasTargetFrame: Bool, from page: URL?) async -> URLRequest? {
        guard !hasTargetFrame, let url = request.url else { return nil }
        if request.httpMethod?.uppercased() != "GET", isLocalDestination(url) {
            error = Self.localFormCopy
            return nil
        }
        guard let target = await followed(url, from: page), await applyReach() else { return nil }
        error = nil
        return URLRequest(url: target)
    }

    func stop() {
        webView?.stopLoading()
        observations.removeAll()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        webView = nil
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if action.request.url?.absoluteString == "about:blank" { return .allow }
        guard let url = action.request.url, url.isFileURL || url.scheme == RemoteFileSchemeHandler.scheme
                || Self.addressURL(url.absoluteString) != nil else {
            error = "This link uses an unsupported address type."
            return .cancel
        }
        // A load of this app's own, and going back or reloading, has no page asking for it.
        let isOwn = url == loadedFile || [.backForward, .reload].contains(action.navigationType)
        let source = isOwn && url.scheme == RemoteFileSchemeHandler.scheme ? url : action.sourceFrame.request.url
        loadedFile = nil
        guard let target = await followed(url, from: source,
                                         inFrame: action.targetFrame?.isMainFrame == false) else { return .cancel }
        if target == url {
            guard await applyReach() else { return .cancel }
            if action.targetFrame?.isMainFrame == true { error = nil }
            return .allow
        }
        // Navigating the web view in place would send it to the phone's own loopback, so the
        // request is cancelled and reissued under the name `followed` gave it.
        if action.targetFrame?.isMainFrame == false { return .cancel }
        if action.request.httpMethod?.uppercased() != "GET" {
            error = Self.localFormCopy
        } else {
            await show(target, as: url)
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let request = action.request
        let hasTargetFrame = action.targetFrame != nil
        let page = action.sourceFrame.request.url
        Task {
            if let next = await newWindowRequest(request, hasTargetFrame: hasTargetFrame, from: page) {
                self.webView?.load(next)
            }
        }
        return nil
    }

    /// A certificate is checked in full, for the host the server really connected to.
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition,
                                                                   URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
              let host = RemoteLoopback.realHost(space.host) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        var failure: CFError?
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustEvaluateWithError(trust, &failure) else {
            refusedCertificateHost = host
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard self.webView === webView else { return }
        error = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard self.webView === webView else { return }
        if isNetworkFailure { error = nil }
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
        // A certificate refused above only reaches here as a cancelled load.
        let refused = refusedCertificateHost
        refusedCertificateHost = nil
        let cancelled = (failure as NSError).code == NSURLErrorCancelled
        guard !cancelled || refused != nil else { return }
        loading = false
        error = refused.map { "The certificate for \($0) is not trusted, so the page was not opened." }
            ?? failure.localizedDescription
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
    @State private var activeProfileStoreID: UUID?
    @State private var hasStartedStore = false
    @State private var signInLease: BrowserSignInLease?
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
        guard let sourceURL = Self.captureSourceURL(capturedAddress) else {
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
                native.submit(connect: { url in
                    replacementURL = url
                    retryID = UUID()
                }, typed: { url in
                    replacementURL = url
                    Task { await scene.saveBrowserAddress(route, url) }
                })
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
            if scene.browserSharingPending(route) {
                Label("To share sign-ins for this workspace, open Settings.", systemImage: "lock")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("browser-sharing-pending")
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
        .task(id: "\(retryID)|\(scene.serverProblem(route.serverID) == nil)") {
            await startProxy()
        }
        .onChange(of: scene.account?.layout) { _, _ in
            guard hasStartedStore, scene.browserProfileStoreID(route) != activeProfileStoreID else { return }
            retryID = UUID()
        }
        .onDisappear {
            generation = UUID()
            let identifier = storeIdentifier
            let owner = proxyOwner
            proxyOwner = nil
            storeIdentifier = nil
            signInLease?.close()
            signInLease = nil
            native.stop()
            if let identifier {
                scene.browserProfileStores.release(identifier: identifier, owner: storeOwner)
            }
            Task {
                if let owner { await scene.closeBrowserProxy(owner: owner) }
            }
        }
    }

    /// Another web view wants the shared data store. Only one live view can use it, because the
    /// loopback proxy is configured on the store rather than the view.
    private func standDownFromStore() async {
        generation = UUID()
        let previous = proxyOwner
        proxyOwner = nil
        storeIdentifier = nil
        signInLease?.close()
        signInLease = nil
        native.stop()
        if let previous { await scene.closeBrowserProxy(owner: previous) }
        native.error = "Another browser tab for this workspace took over the shared session. Reload to use it here."
    }

    private func releaseStore() {
        signInLease?.close()
        signInLease = nil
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

    /// Captures require a real source URL. The names this app gives a server's own addresses are
    /// never context for an agent.
    static func captureSourceURL(_ url: URL?) -> URL? {
        guard let url, url.scheme != RemoteFileSchemeHandler.scheme,
              !RemoteLoopback.isVirtual(url.host?.lowercased() ?? "") else { return nil }
        return url
    }

    private func startProxy() async {
        let token = UUID()
        generation = token
        native.stop()
        releaseStore()
        storeIdentifier = nil
        let previousOwner = proxyOwner
        proxyOwner = nil
        if let previousOwner { await scene.closeBrowserProxy(owner: previousOwner) }
        guard generation == token, !Task.isCancelled else { return }
        let destination = replacementURL ?? scene.browserAddress(route) ?? route.url
        do {
            proxyOwner = token
            let endpoint = try await scene.openBrowserProxy(route, owner: token)
            guard generation == token, !Task.isCancelled else {
                await scene.closeBrowserProxy(owner: token)
                return
            }
            let profileStoreID = scene.browserProfileStoreID(route)
            activeProfileStoreID = profileStoreID
            hasStartedStore = true
            let syncProfileID = scene.browserSyncProfileID(route) ?? route.workspaceID
            let identifier = BrowserProfileStores.identifier(
                hostID: route.hostID, profileStoreID: profileStoreID, workspaceID: route.workspaceID
            )
            storeIdentifier = identifier
            let owner = UUID()
            storeOwner = owner
            // Awaits any previous holder standing down, so two views never share the proxy setting.
            let store = await scene.browserProfileStores.acquire(
                identifier: identifier, owner: owner, hostID: route.hostID
            ) { @MainActor in await standDownFromStore() }
            guard generation == token, !Task.isCancelled else {
                scene.browserProfileStores.release(identifier: identifier, owner: owner)
                await scene.closeBrowserProxy(owner: token)
                return
            }
            let client = try scene.fileClient(route.serverID)
            let originScope = profileStoreID ?? route.tabID
            var pendingLease: BrowserSignInLease?
            if let account = scene.account, let signIns = account.browserSignIns,
               let channel = account.client(for: route.serverID) {
                pendingLease = await signIns.connect(
                    store: store, profile: syncProfileID, serverID: route.serverID,
                    client: channel, virtual: true, originScope: originScope,
                    allowed: { [weak scene, weak account] in
                        guard generation == token, let scene, let account, scene.account === account else { return false }
                        guard let layout = account.layout else { return false }
                        return layout.browserSharingAllowed(tabID: route.tabID, profile: syncProfileID,
                                                            serverID: route.serverID)
                    })
            }
            guard generation == token, !Task.isCancelled else {
                pendingLease?.close()
                scene.browserProfileStores.release(identifier: identifier, owner: owner)
                await scene.closeBrowserProxy(owner: token)
                return
            }
            signInLease = pendingLease
            try await native.start(endpoint, url: destination, scopeID: originScope,
                                   dataStore: store) { client.fileContents(path: $0, within: $1) }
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
