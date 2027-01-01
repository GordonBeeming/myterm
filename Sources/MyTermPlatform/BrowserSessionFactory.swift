import MyTermCore
import WebKit

@MainActor
public protocol BrowserSessionFactory {
    func makeSession(profile: BrowserDataProfile) -> BrowserSessionController
    /// A session with its own data store and handlers, for a tab of another server.
    func makeSession(configuration: WKWebViewConfiguration) -> BrowserSessionController
}

extension BrowserSessionFactory {
    public func makeSession(configuration: WKWebViewConfiguration) -> BrowserSessionController {
        BrowserSessionController(configuration: configuration)
    }
}

public struct WebKitBrowserSessionFactory: BrowserSessionFactory, Sendable {
    /// Chords every session this factory builds will refuse to hand to web content. The app supplies its
    /// own command table here; the empty default keeps the plain-WebKit behaviour for callers that don't
    /// care (tests, previews).
    private let reservedChords: [KeyChord]

    public init(reservedChords: [KeyChord] = []) {
        self.reservedChords = reservedChords
    }

    public func makeSession(profile: BrowserDataProfile) -> BrowserSessionController {
        BrowserSessionController(profile: profile, reservedChords: reservedChords)
    }

    public func makeSession(configuration: WKWebViewConfiguration) -> BrowserSessionController {
        BrowserSessionController(configuration: configuration, reservedChords: reservedChords)
    }
}
