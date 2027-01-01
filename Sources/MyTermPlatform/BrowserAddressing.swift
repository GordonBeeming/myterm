import Foundation
import WebKit

/// For a tab whose pages are not where their addresses say, such as one of another server's. The
/// address a person sees and saves stays the real one; only WebKit is told another.
@MainActor
public protocol BrowserAddressing: AnyObject {
    /// Brings up whatever carries the pages. Asked before every load the app makes, after
    /// `loadable`, so that a reload recovers after a failure.
    func prepare(_ webView: WKWebView) async throws
    /// What WebKit should load for `url`. `page` is the address of the page that asked, or nil when
    /// a person or the app did. `inFrame` is for a frame inside that page. Throws when this page may
    /// not go there. It takes time, because where a name leads has to be looked up.
    func loadable(_ url: URL, from page: URL?, inFrame: Bool) async throws -> URL
    /// The real address of something WebKit is showing.
    func shown(_ url: URL) -> URL
    /// The host a certificate offered for `host` has to be good for, when that is not `host` itself.
    func certificateHost(for host: String) -> String?
}
