import MyTermCore
import MyTermPlatform

struct BrowserAddressFocusRequest: Equatable, Sendable {
    let sessionID: BrowserSessionID
    let token: UInt64
}

struct BrowserFindRequest: Equatable, Sendable {
    let sessionID: BrowserSessionID
    let token: UInt64
    /// Text to search for as soon as the find bar opens; nil leaves the bar to the person.
    var query: String?
    /// With a query, the match to land on, counting from the top of the page with the first as 0.
    /// Nil searches for the next match as the find bar always has.
    var occurrence: Int?

    init(sessionID: BrowserSessionID, token: UInt64, query: String? = nil, occurrence: Int? = nil) {
        self.sessionID = sessionID
        self.token = token
        self.query = query
        self.occurrence = occurrence
    }
}

@MainActor
extension AppModel {
    var hasSelectedBrowserTab: Bool {
        selectedBrowserController != nil
    }

    var decreaseZoomOrFontCommandTitle: String {
        hasSelectedBrowserTab ? "Zoom Out" : "Decrease Workspace Font Size"
    }

    var increaseZoomOrFontCommandTitle: String {
        hasSelectedBrowserTab ? "Zoom In" : "Increase Workspace Font Size"
    }

    func decreaseZoomOrFontSize() {
        hasSelectedBrowserTab ? zoomOutSelectedBrowser() : adjustSelectedWorkspaceFontSize(by: -1)
    }

    func increaseZoomOrFontSize() {
        hasSelectedBrowserTab ? zoomInSelectedBrowser() : adjustSelectedWorkspaceFontSize(by: 1)
    }

    var canSelectedBrowserGoBack: Bool { selectedBrowserController?.state.canGoBack == true }
    var canSelectedBrowserGoForward: Bool { selectedBrowserController?.state.canGoForward == true }
    var canStopSelectedBrowser: Bool { selectedBrowserController?.state.isLoading == true }

    func goBackInSelectedBrowser() { selectedBrowserController?.goBack() }
    func goForwardInSelectedBrowser() { selectedBrowserController?.goForward() }
    func reloadSelectedBrowser() { selectedBrowserController?.reload() }
    func reloadSelectedBrowserFromOrigin() { selectedBrowserController?.reloadFromOrigin() }

    func stopSelectedBrowser() {
        guard canStopSelectedBrowser else { return }
        selectedBrowserController?.stopLoading()
    }

    func requestSelectedBrowserAddressFocus() {
        guard let browserID = selectedTab?.browserSession?.id,
              browserControllers[browserID] != nil else { return }
        nextBrowserAddressFocusToken &+= 1
        browserAddressFocusRequest = BrowserAddressFocusRequest(
            sessionID: browserID,
            token: nextBrowserAddressFocusToken
        )
    }

    func acknowledgeBrowserAddressFocus(sessionID: BrowserSessionID, token: UInt64) {
        guard browserAddressFocusRequest == BrowserAddressFocusRequest(
            sessionID: sessionID,
            token: token
        ) else { return }
        browserAddressFocusRequest = nil
    }

    var canFindInSelectedTab: Bool {
        hasSelectedBrowserTab || selectedTab?.terminalSession != nil
    }

    /// Cmd+F: a browser tab gets its own find bar, a terminal tab gets the engine's scrollback find bar.
    func findInSelectedTab() {
        if hasSelectedBrowserTab {
            requestSelectedBrowserFind()
        } else if let sessionID = selectedTab?.terminalSession?.id {
            terminalSessions[sessionID]?.showFind()
        }
    }

    func requestSelectedBrowserFind() {
        guard let browserID = selectedTab?.browserSession?.id,
              browserControllers[browserID] != nil else { return }
        nextBrowserFindToken &+= 1
        browserFindRequest = BrowserFindRequest(sessionID: browserID, token: nextBrowserFindToken)
    }

    /// Opens the find bar of a specific browser session with `query` already searched.
    func requestBrowserFind(in sessionID: BrowserSessionID, query: String, occurrence: Int? = nil) {
        guard browserControllers[sessionID] != nil else { return }
        nextBrowserFindToken &+= 1
        browserFindRequest = BrowserFindRequest(
            sessionID: sessionID, token: nextBrowserFindToken, query: query, occurrence: occurrence
        )
    }

    func acknowledgeBrowserFind(sessionID: BrowserSessionID, token: UInt64) {
        guard let request = browserFindRequest, request.sessionID == sessionID, request.token == token else { return }
        browserFindRequest = nil
    }

    func findInSelectedBrowser(_ query: String, backwards: Bool = false) {
        selectedBrowserController?.find(query, backwards: backwards)
    }

    func zoomInSelectedBrowser() { selectedBrowserController?.zoomIn() }
    func zoomOutSelectedBrowser() { selectedBrowserController?.zoomOut() }
    func resetSelectedBrowserZoom() { selectedBrowserController?.resetZoom() }

    private var selectedBrowserController: BrowserSessionController? {
        guard let browserID = selectedWorkspace.focusedTabGroup?.selectedTab.browserSession?.id else {
            return nil
        }
        return browserControllers[browserID]
    }
}
