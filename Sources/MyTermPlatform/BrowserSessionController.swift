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
    public var allowsLocalFileJavaScript: Bool {
        didSet {
            guard allowsLocalFileJavaScript != oldValue,
                  webView.url?.isFileURL == true else { return }
            reload()
        }
    }
    private var observations = [NSKeyValueObservation]()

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

    public func load(url: URL) throws {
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
        webView.reload()
    }

    public func reloadFromOrigin() {
        lastAction = .reloadFromOrigin
        webView.reloadFromOrigin()
    }

    public func stopLoading() {
        lastAction = .stop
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
            for: url,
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
           onNewTabRequest(url) {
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
           onNewTabRequest(url) {
            return
        }
        webView.load(request)
    }

    private func refreshState() {
        state.url = webView.url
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
        state.errorDescription = error.localizedDescription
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

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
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
