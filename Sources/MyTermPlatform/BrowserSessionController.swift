import AppKit
@preconcurrency import WebKit
import Foundation
import MyTermCore
import OSLog
import SwiftUI

public struct BrowserSessionState: Equatable, Sendable {
    public fileprivate(set) var url: URL?
    public fileprivate(set) var title: String?
    public fileprivate(set) var canGoBack: Bool
    public fileprivate(set) var canGoForward: Bool
    public fileprivate(set) var isLoading: Bool
    public fileprivate(set) var estimatedProgress: Double
    public fileprivate(set) var errorDescription: String?

    public init(
        url: URL? = nil,
        title: String? = nil,
        canGoBack: Bool = false,
        canGoForward: Bool = false,
        isLoading: Bool = false,
        estimatedProgress: Double = 0,
        errorDescription: String? = nil
    ) {
        self.url = url
        self.title = title
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.isLoading = isLoading
        self.estimatedProgress = estimatedProgress
        self.errorDescription = errorDescription
    }
}

@MainActor
final class MyTermWebView: WKWebView {
    /// Chords the app owns. Empty means "let the page have everything", which is what the plain
    /// `WKWebView` behaviour was before this existed.
    var reservedChords: [KeyChord] = []

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // AppKit offers key-downs to the key window's view hierarchy before the main menu, and WebKit
        // answers `true` for any chord the page handles — so a web page silently shadows the app's own
        // menu commands. Returning `false` here leaves the event unclaimed, and AppKit carries on to the
        // menu where the command actually lives. Verified both directions: without this the page's
        // handler runs and the menu item never fires.
        if KeyChordMatcher.matchesAny(reservedChords, event: event) {
            Logger.browserKeyEquivalents.trace(
                "Declining reserved chord so the app menu can claim it: \(event.charactersIgnoringModifiers ?? "", privacy: .public)"
            )
            return false
        }
        return super.performKeyEquivalent(with: event)
    }
}

private extension Logger {
    static let browserKeyEquivalents = Logger(
        subsystem: "com.gordonbeeming.myterm",
        category: "browser-key-equivalents"
    )
}

enum BrowserSessionAction: Equatable, Sendable {
    case back
    case forward
    case reload
    case reloadFromOrigin
    case stop
    case find(query: String, backwards: Bool)
    case zoomIn
    case zoomOut
    case resetZoom
}

@MainActor
public final class BrowserSessionController: NSObject, ObservableObject {
    @Published public private(set) var state = BrowserSessionState()
    private(set) var lastAction: BrowserSessionAction?

    public let webView: WKWebView
    public var onCloseRequest: (() -> Void)?
    /// Answers `true` when the host opened a tab for the URL. A `false` leaves the click to its
    /// ordinary navigation, so links a tab cannot own (mail links, untrusted files) still work.
    public var onNewTabRequest: ((URL) -> Bool)?
    private var refusedCertificateHost: String?
    public var allowsLocalFileJavaScript: Bool {
        didSet {
            guard allowsLocalFileJavaScript != oldValue,
                  currentAddress?.isFileURL == true else { return }
            reload()
        }
    }
    /// Set before the first load, for a tab of another server.
    public var addressing: (any BrowserAddressing)?
    /// One-time asynchronous work (such as hydrating account sign-ins) that must finish before
    /// this controller issues its first request.
    public var beforeFirstLoad: (@MainActor () async -> Void)?
    /// What was last asked for, which is where a reload goes while nothing has loaded.
    private var requested: URL?
    private var loadTask: Task<Void, Never>?
    private var hasPassedFirstLoad = false
    private var observations = [NSKeyValueObservation]()

    /// The address of the page as a person knows it.
    public var currentAddress: URL? {
        guard let url = webView.url else { return nil }
        return addressing?.shown(url) ?? url
    }

    public convenience override init() {
        self.init(configuration: WKWebViewConfiguration())
    }

    public convenience init(allowsLocalFileJavaScript: Bool) {
        self.init(
            configuration: WKWebViewConfiguration(),
            allowsLocalFileJavaScript: allowsLocalFileJavaScript
        )
    }

    public convenience init(
        profile: BrowserDataProfile,
        reservedChords: [KeyChord] = [],
        allowsLocalFileJavaScript: Bool = false
    ) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: profile.persistentStoreID)
        self.init(
            configuration: configuration,
            reservedChords: reservedChords,
            allowsLocalFileJavaScript: allowsLocalFileJavaScript
        )
    }

    public init(
        configuration: WKWebViewConfiguration,
        reservedChords: [KeyChord] = [],
        allowsLocalFileJavaScript: Bool = false
    ) {
        if #available(macOS 15.0, *) {
            // WebKit's macOS header hides this public property when the deployment target is below 15.
            configuration.setValue(
                NSWritingToolsBehavior.none.rawValue,
                forKey: "writingToolsBehavior"
            )
        }
        let webView = MyTermWebView(frame: .zero, configuration: configuration)
        webView.reservedChords = reservedChords
        self.webView = webView
        self.allowsLocalFileJavaScript = allowsLocalFileJavaScript
        super.init()

        webView.navigationDelegate = self
        webView.uiDelegate = self
        observations = [
            webView.observe(\.url, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refreshState() }
            },
            webView.observe(\.title, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refreshState() }
            },
            webView.observe(\.canGoBack, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refreshState() }
            },
            webView.observe(\.canGoForward, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refreshState() }
            },
            webView.observe(\.isLoading, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refreshState() }
            },
            webView.observe(\.estimatedProgress, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refreshState() }
            },
        ]
        refreshState()
    }

    deinit {
        observations.forEach { $0.invalidate() }
    }

    public func load(address: String) throws {
        try load(url: BrowserURLNormalizer.normalize(address))
    }

    static func fileReadAccessBoundary(for url: URL) -> URL {
        url.deletingLastPathComponent()
    }

    public func reportProfileChange() {
        state.errorDescription = "The browser profile changed. Reopen this tab to share sign-ins with the new profile."
    }

    public func load(url: URL) throws {
        if !hasPassedFirstLoad, let beforeFirstLoad,
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            loadTask?.cancel()
            loadTask = Task { [weak self] in
                await beforeFirstLoad()
                guard let self, !Task.isCancelled else { return }
                self.hasPassedFirstLoad = true
                self.loadTask = nil
                do { try self.load(url: url) }
                catch { self.record(error: error) }
            }
            return
        }
        if let addressing {
            guard ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else {
                throw BrowserURLNormalizationError.invalidAddress(url.absoluteString)
            }
            load(url, through: addressing)
            return
        }
        switch url.scheme?.lowercased() {
        case "http", "https":
            state.errorDescription = nil
            webView.load(URLRequest(url: url))
        case "file":
            guard url.isFileURL,
                  !url.path.isEmpty,
                  FileManager.default.fileExists(atPath: url.path) else {
                throw BrowserURLNormalizationError.invalidAddress(url.absoluteString)
            }
            state.errorDescription = nil
            webView.loadFileURL(
                url,
                allowingReadAccessTo: Self.fileReadAccessBoundary(for: url)
            )
        default:
            throw BrowserURLNormalizationError.invalidAddress(url.absoluteString)
        }
    }

    private func load(_ url: URL, through addressing: any BrowserAddressing) {
        loadTask?.cancel()
        requested = url
        state.url = url
        state.errorDescription = nil
        state.isLoading = true
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let target = try await addressing.loadable(url, from: nil, inFrame: false)
                try await addressing.prepare(webView)
                try Task.checkCancellation()
                webView.load(URLRequest(url: target))
            } catch is CancellationError {
                return
            } catch {
                state.errorDescription = error.localizedDescription
                state.isLoading = false
            }
        }
    }

    public func goBack() {
        guard webView.canGoBack else { return }
        lastAction = .back
        webView.goBack()
    }

    public func goForward() {
        guard webView.canGoForward else { return }
        lastAction = .forward
        webView.goForward()
    }

    public func reload() {
        lastAction = .reload
        if let addressing, let address = currentAddress ?? requested,
           webView.url == nil || state.errorDescription != nil {
            load(address, through: addressing)
            return
        }
        webView.reload()
    }

    public func reloadFromOrigin() {
        lastAction = .reloadFromOrigin
        webView.reloadFromOrigin()
    }

    public func stopLoading() {
        lastAction = .stop
        loadTask?.cancel()
        webView.stopLoading()
    }

    public func find(
        _ query: String,
        backwards: Bool = false,
        completion: ((Bool) -> Void)? = nil
    ) {
        guard !query.isEmpty else {
            completion?(false)
            return
        }
        lastAction = .find(query: query, backwards: backwards)
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        webView.find(query, configuration: configuration) { result in
            completion?(result.matchFound)
        }
    }

    /// `pageText`, but a cancelled caller gets nil straight away. WebKit cannot abandon a script
    /// that is running, so its late answer is dropped instead of being waited for.
    public func pageTextUnlessCancelled(maximumCharacters: Int) async -> String? {
        let relay = PageTextRelay()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                relay.install(continuation)
                Task { @MainActor [weak self] in
                    // A cancellation that landed before this task ran has already answered, and the
                    // script is not worth starting for a result nobody will read.
                    guard !relay.isFinished else { return }
                    relay.finish(with: await self?.pageText(maximumCharacters: maximumCharacters))
                }
            }
        } onCancel: {
            relay.finish(with: nil)
        }
    }

    /// Most finds `findOccurrence` will step through. Each step is a round trip to the web
    /// process, so reaching a match thousands of matches down would keep the page busy for seconds;
    /// beyond this the caller opens the find bar on the word and leaves the stepping to the person.
    public static let maximumOccurrenceSteps = 200

    /// Selects the match of `query` that has `occurrence` matches before it in the page, with the
    /// first match being 0. WebKit's find continues from the page's current selection, so the
    /// selection is cleared first to start from the top, and the find is then stepped forward
    /// `occurrence + 1` times without wrapping. Stepping, rather than selecting a range from the
    /// page's own text, keeps the count WebKit's: it also finds a word split across inline
    /// elements and skips hidden text, which a walk over text nodes would count differently.
    /// Returns false, leaving the page alone, for an occurrence past `maximumOccurrenceSteps`, and
    /// false as soon as the caller is cancelled or the page has fewer matches.
    public func findOccurrence(_ query: String, occurrence: Int) async -> Bool {
        guard !query.isEmpty, occurrence >= 0, occurrence < Self.maximumOccurrenceSteps,
              !Task.isCancelled else { return false }
        lastAction = .find(query: query, backwards: false)
        let configuration = WKFindConfiguration()
        configuration.wraps = false
        do {
            _ = try await webView.evaluateJavaScript("window.getSelection().removeAllRanges()")
        } catch {
            // A page that is loading, blocked or crashed rejects script; there is nothing to select.
            return false
        }
        for _ in 0...occurrence {
            guard !Task.isCancelled else { return false }
            let found = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                webView.find(query, configuration: configuration) { continuation.resume(returning: $0.matchFound) }
            }
            guard found, !Task.isCancelled else { return false }
        }
        return true
    }

    /// The page's visible text, truncated to `maximumCharacters`, read on demand for a local search.
    /// It is never stored or sent anywhere; `captureContext()` still deliberately excludes document dumps.
    /// Returns nil when the page has no text or cannot be read yet.
    public func pageText(maximumCharacters: Int) async -> String? {
        guard maximumCharacters > 0 else { return nil }
        let script = "document.body ? document.body.innerText.slice(0, \(maximumCharacters)) : ''"
        do {
            let result = try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
            guard let text = result as? String, !text.isEmpty else { return nil }
            return text
        } catch {
            // A page that is still loading, blocked or crashed rejects script evaluation. That is an
            // expected state for a search over open pages, so it reads as "no text" instead of an error.
            return nil
        }
    }

    public func zoomIn() {
        lastAction = .zoomIn
        webView.pageZoom = min(webView.pageZoom + 0.1, 5)
    }

    public func zoomOut() {
        lastAction = .zoomOut
        webView.pageZoom = max(webView.pageZoom - 0.1, 0.25)
    }

    public func resetZoom() {
        lastAction = .resetZoom
        webView.pageZoom = 1
    }

    /// WebKit reports the mouse button as a pressed-button mask (`1 << NSEvent.buttonNumber`), so the
    /// middle button arrives as 4 while AppKit calls that same button 2. Reading it as an index sends
    /// middle clicks down the same path as an ordinary click.
    static let middleMouseButtonMask = 4

    static func opensInNewTab(
        navigationType: WKNavigationType,
        buttonNumber: Int,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Bool {
        guard navigationType == .linkActivated else { return false }
        return buttonNumber & middleMouseButtonMask != 0 || modifierFlags.contains(.command)
    }

    static func configureNavigationPreferences(
        _ preferences: WKWebpagePreferences,
        for url: URL?,
        allowsLocalFileJavaScript: Bool = false
    ) {
        preferences.allowsContentJavaScript = url?.isFileURL != true || allowsLocalFileJavaScript
    }

    static func isHandledContentNavigation(_ error: Error) -> Bool {
        let error = error as NSError
        // WebKit reports this private-domain code after its built-in PDF or
        // media viewer successfully takes ownership of a navigation.
        return error.domain == "WebKitErrorDomain" && error.code == 204
    }

    func decideNavigationPolicy(
        for url: URL?,
        navigationType: WKNavigationType,
        buttonNumber: Int,
        modifierFlags: NSEvent.ModifierFlags,
        isTargetingAFrame: Bool,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor @Sendable (
            WKNavigationActionPolicy,
            WKWebpagePreferences
        ) -> Void
    ) {
        Self.configureNavigationPreferences(
            preferences,
            for: url.map { addressing?.shown($0) ?? $0 },
            allowsLocalFileJavaScript: allowsLocalFileJavaScript
        )
        // A middle or command click on a link already targeting a frame would replace this pane, so the
        // navigation is cancelled and handed to a new tab instead. WebKit resolves the link itself,
        // which is why no hit-testing happens here: it sees shadow roots and subframes that a script
        // reading `document.elementFromPoint` cannot.
        if isTargetingAFrame,
           Self.opensInNewTab(
               navigationType: navigationType,
               buttonNumber: buttonNumber,
               modifierFlags: modifierFlags
           ),
           let url,
           let onNewTabRequest,
           onNewTabRequest(addressing?.shown(url) ?? url) {
            decisionHandler(.cancel, preferences)
            return
        }
        decisionHandler(.allow, preferences)
    }

    func handleNewWindowRequest(
        _ request: URLRequest,
        navigationType: WKNavigationType,
        buttonNumber: Int,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        if Self.opensInNewTab(
               navigationType: navigationType,
               buttonNumber: buttonNumber,
               modifierFlags: modifierFlags
           ),
           let url = request.url,
           let onNewTabRequest,
           onNewTabRequest(addressing?.shown(url) ?? url) {
            return
        }
        webView.load(request)
    }

    /// Whether a navigation was taken over because WebKit must not make it as it stands: it would
    /// reach this Mac's own network rather than the server's.
    private func redirects(_ action: WKNavigationAction, through addressing: any BrowserAddressing) async -> Bool {
        guard let url = action.request.url, url.absoluteString != "about:blank" else { return false }
        // A page may hold frames of other sites, and those do not ask in its name.
        let inFrame = action.targetFrame?.isMainFrame == false
        let page = inFrame ? action.sourceFrame.request.url.map(addressing.shown) : currentAddress
        do {
            let target = try await addressing.loadable(url, from: page, inFrame: inFrame)
            guard target != url else { return false }
            // A frame or a form cannot be sent again under another name without changing what it does.
            if inFrame { return true }
            if action.request.httpMethod?.uppercased() != "GET" {
                state.errorDescription = "A form cannot be sent to this address. Use an address relative to the page."
                return true
            }
            webView.load(URLRequest(url: target))
        } catch {
            // The page around the frame is fine, and is what the tab is about.
            if !inFrame { state.errorDescription = error.localizedDescription }
        }
        return true
    }

    private func refreshState() {
        // While the way to another server is coming up, the address asked for stands.
        state.url = currentAddress ?? (addressing == nil ? nil : requested)
        state.title = webView.title
        state.canGoBack = webView.canGoBack
        state.canGoForward = webView.canGoForward
        state.isLoading = webView.isLoading
        state.estimatedProgress = webView.estimatedProgress
    }

    private func record(error: Error) {
        if Self.isHandledContentNavigation(error) {
            state.errorDescription = nil
            refreshState()
            return
        }
        // A certificate refused above only reaches here as a cancelled load. It is said as WebKit
        // says it for a tab that loads this host directly.
        if let host = refusedCertificateHost, (error as NSError).domain == NSURLErrorDomain,
           (error as NSError).code == NSURLErrorCancelled {
            state.errorDescription = "The certificate for this server is invalid. You might be connecting "
                + "to a server that is pretending to be “\(host)” which could put your confidential "
                + "information at risk."
        } else {
            state.errorDescription = error.localizedDescription
        }
        refusedCertificateHost = nil
        state.isLoading = false
    }
}

extension BrowserSessionController: WKUIDelegate {
    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard navigationAction.targetFrame == nil else { return nil }
        handleNewWindowRequest(
            navigationAction.request,
            navigationType: navigationAction.navigationType,
            buttonNumber: navigationAction.buttonNumber,
            modifierFlags: navigationAction.modifierFlags
        )
        return nil
    }

    public func webViewDidClose(_ webView: WKWebView) {
        onCloseRequest?()
    }
}

extension BrowserSessionController: WKNavigationDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @escaping @MainActor @Sendable (
            WKNavigationActionPolicy,
            WKWebpagePreferences
        ) -> Void
    ) {
        let decide = { [self] in
            decideNavigationPolicy(
                for: navigationAction.request.url,
                navigationType: navigationAction.navigationType,
                buttonNumber: navigationAction.buttonNumber,
                modifierFlags: navigationAction.modifierFlags,
                isTargetingAFrame: navigationAction.targetFrame != nil,
                preferences: preferences,
                decisionHandler: decisionHandler
            )
        }
        guard let addressing else {
            decide()
            return
        }
        Task {
            if await redirects(navigationAction, through: addressing) {
                decisionHandler(.cancel, preferences)
            } else {
                decide()
            }
        }
    }

    public func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @MainActor @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust,
              let host = addressing?.certificateHost(for: space.host) else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        // The certificate is checked in full, for the host the server really connected to.
        let status = SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString))
        var failure: CFError?
        guard status == errSecSuccess, SecTrustEvaluateWithError(trust, &failure) else {
            refusedCertificateHost = host
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        refusedCertificateHost = nil
        state.errorDescription = nil
        refreshState()
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        record(error: error)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        record(error: error)
    }
}

/// Hands one result to a continuation exactly once, from whichever of the page's answer and a
/// cancellation arrives first.
private final class PageTextRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String?, Never>?
    private var result: String??

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return result != nil
    }

    func install(_ continuation: CheckedContinuation<String?, Never>) {
        lock.lock()
        if let result {
            lock.unlock()
            continuation.resume(returning: result)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func finish(with text: String?) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = .some(text)
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: text)
    }
}
