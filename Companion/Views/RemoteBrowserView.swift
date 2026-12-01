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
    private var sourceFile: URL?
    private var observations: [NSKeyValueObservation] = []

    /// Called after each committed navigation so a sign-in made here reaches the Mac without waiting
    /// for the tab to close. Debounced by the view that owns this browser.
    var onNavigationCommitted: (() -> Void)?

    func start(
        _ endpoint: RemoteBrowserProxyEndpoint,
        url: URL?,
        sourceFile: URL? = nil,
        dataStore: WKWebsiteDataStore
    ) async throws {
        self.sourceFile = sourceFile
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
        // cookies across a mode switch, a reconnect or leaving the tab.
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
            Task { @MainActor in if self?.webView === view { self?.address = view.url?.absoluteString ?? "" } }
        }]
        webView = view
        if let url { load(Self.remoteURL(url, source: sourceFile, artifactHost: artifactHost)) }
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

    static func requiresMacRendering(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host.contains(":") { return true }
        var address = in_addr()
        return host.withCString { inet_aton($0, &address) == 1 }
    }

    static func addressURL(_ value: String) -> URL? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let input = text.contains("://") ? text : "https://" + text
        guard let url = URL(string: input), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    func submit() {
        guard let url = Self.addressURL(address) else { error = "Enter an HTTP or HTTPS address."; return }
        load(url)
    }

    private func load(_ url: URL) {
        guard Self.addressURL(url.absoluteString) != nil else { error = "Unsupported address type."; return }
        guard !Self.requiresMacRendering(url) else {
            error = "Use Mac rendered mode for localhost or IP addresses."
            return
        }
        error = nil
        address = url.absoluteString
        webView?.load(URLRequest(url: url))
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
        guard !Self.requiresMacRendering(url) else {
            error = "Use Mac rendered mode for localhost or IP addresses."
            decisionHandler(.cancel)
            return
        }
        if action.targetFrame?.isMainFrame == true { error = nil }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, let url = action.request.url { load(url) }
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
    @State private var mode = "native"
    @State private var rendered: RemoteBrowserFrame?
    @State private var renderAddress = ""
    @FocusState private var isEditingAddress: Bool
    @State private var renderError: String?
    @State private var text = ""
    @State private var busy = false
    @State private var generation = UUID()
    @State private var proxyOwner: UUID?
    @State private var rendererOwner: UUID?
    @State private var initialized = false
    @State private var retryID = UUID()
    @State private var fallbackURL: URL?
    @State private var actionRevision = 0
    @State private var viewport = CGSize(width: 1024, height: 768)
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
        if mode == "rendered" {
            guard let rendered else {
                renderError = "Wait for a Mac-rendered frame before capturing context."
                return
            }
            notes.append("Screenshot is the last displayed Mac-rendered frame. Selected text is unavailable in this mode.")
            contextCapture = CompanionBrowserCapture(url: rendered.url, title: route.title,
                selectedText: "", screenshot: rendered.image, notes: notes)
        } else {
            guard let webView = native.webView else {
                native.error = "Wait for the browser to connect before capturing context."
                return
            }
            let capturedURL = webView.url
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
            guard let sourceURL = Self.captureSourceURL(capturedURL, source: route.url,
                                                         artifactHost: native.artifactHost) else {
                native.error = "The current page URL could not be captured safely. Reload the page and capture it again."
                return
            }
            contextCapture = CompanionBrowserCapture(url: sourceURL.absoluteString,
                title: webView.title ?? route.title, selectedText: selected,
                screenshot: screenshot, notes: notes)
        }
    }

    /// The mode the Mac's settings resolve to for this workspace, so it can be set globally, per
    /// folder or per workspace. A Mac too old to send it leaves the native proxy in place.
    private var configuredMode: String {
        let preferences = scene.projection?.workspaces.first { $0.id.rawValue == route.workspaceID }?.preferences
        return preferences?.companionBrowserMode == .macRendered ? "rendered" : "native"
    }

    /// Localhost and IP addresses cannot go through the native proxy, so they override the setting.
    private func mode(for url: URL?) -> String {
        if let url, NativeRemoteBrowser.requiresMacRendering(url) { return "rendered" }
        return configuredMode
    }

    /// Where the tab is now rather than where it opened, which can differ after navigating.
    private var currentPageURL: URL? {
        if mode == "rendered", let address = rendered?.url, let url = URL(string: address) { return url }
        return native.webView?.url ?? route.url
    }

    var body: some View {
        @Bindable var native = native
        VStack(spacing: 0) {
            if mode == "native" {
                browserToolbar(address: $native.address, submit: { native.submit() }) {
                    Button("Back", systemImage: "chevron.left") { native.webView?.goBack() }
                        .labelStyle(.iconOnly).disabled(!native.back)
                    Button("Forward", systemImage: "chevron.right") { native.webView?.goForward() }
                        .labelStyle(.iconOnly).disabled(!native.forward)
                } actions: {
                    Button(native.loading ? "Stop" : "Reload", systemImage: native.loading ? "xmark" : "arrow.clockwise") {
                        if native.loading { native.webView?.stopLoading() }
                        // With no web view there is nothing to reload: this tab was stood down so
                        // another could take the profile's session, and getting it back means
                        // starting the mode over rather than reloading a view that is gone.
                        else if native.webView == nil { retryID = UUID() }
                        else { native.webView?.reload() }
                    }
                    .labelStyle(.iconOnly)
                    tabControls
                }
                if native.loading { ProgressView().progressViewStyle(.linear) }
                if let error = native.error {
                    errorLabel(error)
                    // Switches this tab only; the setting stays as the Mac has it.
                    Button("Open with Mac rendered mode") {
                        fallbackURL = NativeRemoteBrowser.addressURL(native.address)
                        mode = "rendered"
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.bottom, 8)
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
            } else {
                renderedBrowser
            }
        }.buttonStyle(.plain)
        .sheet(item: $contextCapture, onDismiss: {
            if let destination = contextComposer {
                contextComposer = nil
                scene.sheet = .terminalComposer(destination)
            }
        }) { capture in
            BrowserContextHandoffView(scene: scene, browser: route, capture: capture) { contextComposer = $0 }
        }
        .onAppear {
            guard !initialized else { return }
            mode = mode(for: route.url)
            initialized = true
        }
        .onChange(of: configuredMode) {
            guard initialized else { return }
            mode = mode(for: currentPageURL)
        }
        // The connection is part of the key for the same reason the terminal screen's is: a
        // reconnect stops the old local proxy, and now that a retained list keeps this view alive
        // nothing else would start the new one, leaving the web view bound to a dead proxy.
        .task(id: "\(initialized)|\(mode)|\(retryID)|\(scene.connectionID?.uuidString ?? "none")") {
            if initialized { await startMode() }
        }
        .onDisappear {
            generation = UUID()
            cookiePushTask?.cancel()
            cookiePushTask = nil
            native.onNavigationCommitted = nil
            let hadNativeSession = native.webView != nil
            let identifier = storeIdentifier
            let owner = proxyOwner
            let renderOwner = rendererOwner
            proxyOwner = nil
            rendererOwner = nil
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
                do { try await closeRenderer(renderOwner) }
                catch { await DiagnosticsLog.shared.record(category: "browser", "renderer cleanup failed", detail: error.localizedDescription) }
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
        let local = await jar.all()
        let pull = await scene.pullBrowserCookies(route, profileStoreID: profileStoreID)
        let stores = scene.browserProfileStores

        guard pull.isComplete else {
            // A truncated pull cannot say what the Mac no longer has, so nothing is deleted and the
            // baseline is left alone. Applying what did arrive is still safe, since that only adds,
            // and the next session reconciles properly.
            await jar.apply(pull.cookies)
            await DiagnosticsLog.shared.record(
                category: "browser", "cookie pull incomplete",
                detail: "applied=\(pull.cookies.count) without reconciling")
            return
        }

        let plan = BrowserCookieReconciler.plan(
            local: local, remote: pull.cookies, baseline: stores.baseline(identifier: identifier))

        await jar.remove(plan.deleteLocally)
        await jar.apply(plan.applyLocally)
        syncedCookies = plan.synced
        stores.setBaseline(plan.baseline, identifier: identifier)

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
        let current = await CompanionBrowserCookies(dataStore: store).all()
        let outcome = BrowserCookieReconciler.push(
            current: current, synced: syncedCookies, baseline: stores.baseline(identifier: identifier))
        guard !outcome.changed.isEmpty || !outcome.removed.isEmpty else { return }

        let accepted = await scene.pushBrowserCookies(
            route, profileStoreID: profileStoreID,
            cookies: outcome.changed, removed: outcome.removed)
        // Only record the new agreed state if the Mac took the lot; a partial push retries in full.
        guard accepted == outcome.changed.count else { return }
        syncedCookies = Set(current)
        stores.setBaseline(Set(current.map(\.sortKey)), identifier: identifier)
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
            .disabled(isCapturingContext)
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

    private var renderedBrowser: some View {
        VStack(spacing: 0) {
            browserToolbar(address: $renderAddress, submit: {
                send(.navigate, url: NativeRemoteBrowser.addressURL(renderAddress)?.absoluteString ?? renderAddress)
            }) {
                Button("Back", systemImage: "chevron.left") { send(.back) }
                    .labelStyle(.iconOnly).disabled(rendered?.canGoBack != true)
                Button("Forward", systemImage: "chevron.right") { send(.forward) }
                    .labelStyle(.iconOnly).disabled(rendered?.canGoForward != true)
            } actions: {
                Button("Reload", systemImage: "arrow.clockwise") { send(.reload) }
                    .labelStyle(.iconOnly)
                tabControls
            }
            if busy || rendered?.isLoading == true { ProgressView().progressViewStyle(.linear) }
            if let error = renderError ?? rendered?.error {
                errorLabel(error)
                Button("Retry Mac browser") { retryID = UUID() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.bottom, 8)
            }
            GeometryReader { geometry in
                if let frame = rendered, let image = UIImage(data: frame.image) {
                    let fit = Self.fittedSize(image: CGSize(width: frame.width, height: frame.height), bounds: geometry.size)
                    Image(uiImage: image).resizable().frame(width: fit.width, height: fit.height)
                        .contentShape(Rectangle())
                        .gesture(SpatialTapGesture().onEnded { value in
                            send(.tap, x: Double(value.location.x / fit.width), y: Double(value.location.y / fit.height))
                        })
                        .simultaneousGesture(DragGesture(minimumDistance: 12).onEnded { value in
                            send(.scroll, deltaX: Double(-value.translation.width * CGFloat(frame.width) / fit.width),
                                 deltaY: Double(-value.translation.height * CGFloat(frame.height) / fit.height))
                        })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if renderError != nil {
                    ContentUnavailableView("Browser unavailable", systemImage: "network.slash")
                } else { ProgressView("Rendering on Mac").frame(maxWidth: .infinity, maxHeight: .infinity) }
            }
            .onGeometryChange(for: CGSize.self) { Self.renderViewport($0.size) } action: { viewport = $0 }
            HStack {
                TextField("Type into focused field on Mac", text: $text).autocorrectionDisabled()
                    .onSubmit { sendText() }
                Button("Send", systemImage: "paperplane") { sendText() }.disabled(text.isEmpty)
                Button("Enter") { send(.key, key: .enter) }
                Button("⌫") { send(.key, key: .backspace) }
                Button("Tab") { send(.key, key: .tab) }
            }.padding(8)
        }
    }

    /// Captures require a real source URL. The private artifact transport address is never context
    /// for an agent, including when a source mapping is missing or navigation reaches another host.
    static func captureSourceURL(_ url: URL?, source: URL?, artifactHost: String) -> URL? {
        guard let resolved = renderingURL(url, source: source, artifactHost: artifactHost) else { return nil }
        let host = resolved.host?.lowercased() ?? ""
        guard host != "myterm-artifact.invalid", !host.hasSuffix(".myterm-artifact.invalid") else { return nil }
        return resolved
    }

    static func renderingURL(_ url: URL?, source: URL?, artifactHost: String) -> URL? {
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

    static func pollDelay(failures: Int) -> Double {
        min(8, 0.8 * pow(2, Double(max(0, min(4, failures)))))
    }

    static func renderViewport(_ available: CGSize) -> CGSize {
        CGSize(width: max(320, min(1600, available.width.rounded())),
               height: max(240, min(1200, available.height.rounded())))
    }

    static func fittedSize(image: CGSize, bounds: CGSize) -> CGSize {
        guard image.width > 0, image.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width / image.width, bounds.height / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }

    private func startMode() async {
        let token = UUID()
        generation = token
        let previousRendererOwner = rendererOwner
        rendererOwner = nil
        let renderedURL = rendered.flatMap { $0.url.isEmpty ? nil : URL(string: $0.url) }
        let previousURL = fallbackURL?.absoluteString ?? (mode == "rendered"
            ? Self.renderingURL(native.webView?.url ?? renderedURL, source: route.url, artifactHost: native.artifactHost)?.absoluteString
            : renderedURL?.absoluteString)
        fallbackURL = nil
        // Hand this view's sign-ins back before the web view goes, so switching to Mac rendered keeps
        // whatever was signed in here.
        cookiePushTask?.cancel()
        cookiePushTask = nil
        native.onNavigationCommitted = nil
        let hadNativeSession = native.webView != nil
        native.stop()
        if hadNativeSession { await pushCookies() }
        releaseStore()
        storeIdentifier = nil
        busy = false
        renderError = nil
        if let owner = proxyOwner { await scene.closeBrowserProxy(route, owner: owner) }
        proxyOwner = nil
        guard generation == token, !Task.isCancelled else { return }
        do {
            if mode == "native" {
                do { try await closeRenderer(previousRendererOwner) }
                catch {
                    await DiagnosticsLog.shared.record(category: "browser", "renderer cleanup failed", detail: error.localizedDescription)
                }
                guard generation == token, !Task.isCancelled else { return }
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
                try await native.start(endpoint, url: previousURL.flatMap(URL.init(string:)) ?? route.url,
                                       sourceFile: route.url, dataStore: store)
            } else {
                rendered = nil
                rendererOwner = token
                let frame = try await browserCommand(.open, url: previousURL, rendererID: token)
                guard generation == token, !Task.isCancelled else { return }
                rendered = frame
                renderAddress = rendered?.url ?? ""
                var failures = 0
                while !Task.isCancelled, generation == token {
                    try await Task.sleep(for: .seconds(Self.pollDelay(failures: failures)))
                    guard !busy else { continue }
                    let revision = actionRevision
                    do {
                        let action: RemoteBrowserAction = failures >= 3 ? .open : .snapshot
                        let recoveryURL = rendered?.url
                        let recoveryScheme = recoveryURL.flatMap(URL.init(string:))?.scheme?.lowercased() ?? ""
                        let address = action == .open && ["http", "https", "file"].contains(recoveryScheme) ? recoveryURL : nil
                        let frame = try await browserCommand(action, url: address, rendererID: token)
                        guard generation == token else { return }
                        if !busy, actionRevision == revision {
                            rendered = frame
                            if !isEditingAddress { renderAddress = frame.url }
                        }
                        renderError = nil
                        failures = 0
                    } catch is CancellationError { return }
                    catch {
                        guard generation == token else { return }
                        failures = min(failures + 1, 4)
                        renderError = error.localizedDescription
                    }
                }
            }
        } catch is CancellationError { return }
        catch {
            guard generation == token else { return }
            if mode == "native" { native.error = error.localizedDescription }
            else { renderError = error.localizedDescription }
        }
    }

    private func sendText() {
        guard !busy, !text.isEmpty else { return }
        let value = text
        send(.text, text: value)
    }

    private func send(_ action: RemoteBrowserAction, url: String? = nil, x: Double? = nil, y: Double? = nil,
                      deltaX: Double? = nil, deltaY: Double? = nil, text: String? = nil, key: RemoteBrowserKey? = nil) {
        guard !busy else { return }
        busy = true
        actionRevision += 1
        let token = generation
        Task {
            defer { if generation == token { busy = false } }
            do {
                let frame = try await browserCommand(action, url: url, x: x, y: y,
                    deltaX: deltaX, deltaY: deltaY, text: text, key: key, rendererID: token)
                guard generation == token else { return }
                rendered = frame
                if action == .text, self.text == text { self.text = "" }
                renderAddress = frame.url
                renderError = nil
            } catch RemoteError.timedOut {
                if generation == token {
                    renderError = "The response timed out. The Mac may have already applied this action; check the page before retrying."
                }
            } catch { if generation == token { renderError = error.localizedDescription } }
        }
    }

    private func closeRenderer(_ owner: UUID?) async throws {
        guard let owner else { return }
        let request = try RemoteBrowserRequest(action: .close, rendererID: owner)
        _ = try await scene.command(.browserInteract, metadata: MessageMetadata(
            hostID: route.hostID, workspaceID: route.workspaceID, groupID: route.groupID, tabID: route.tabID),
            payload: JSONEncoder().encode(request))
    }

    private func browserCommand(_ action: RemoteBrowserAction, url: String? = nil,
        x: Double? = nil, y: Double? = nil, deltaX: Double? = nil, deltaY: Double? = nil,
        text: String? = nil, key: RemoteBrowserKey? = nil, rendererID: UUID? = nil) async throws -> RemoteBrowserFrame {
        let request = try RemoteBrowserRequest(action: action, rendererID: rendererID, width: Int(viewport.width), height: Int(viewport.height), url: url, x: x, y: y,
            deltaX: deltaX.map { max(-2000, min(2000, $0)) },
            deltaY: deltaY.map { max(-2000, min(2000, $0)) }, text: text, key: key)
        let data = try await scene.command(.browserInteract, metadata: MessageMetadata(
            hostID: route.hostID, workspaceID: route.workspaceID, groupID: route.groupID, tabID: route.tabID),
            payload: JSONEncoder().encode(request))
        return try JSONDecoder().decode(RemoteBrowserFrame.self, from: data ?? Data())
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
