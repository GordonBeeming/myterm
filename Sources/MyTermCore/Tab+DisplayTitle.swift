import Foundation

public extension Tab {
    /// The title a tab shows when the user has not named it.
    var automaticDisplayTitle: String {
        // The agent conversation is what a pane running one is about, so its name outranks the
        // generic label. A title the user typed still wins over both.
        if let agentTitle = terminalSession?.agentTitle { return agentTitle }
        switch content {
        case .terminal: return "Terminal"
        case .browser(let browser): return browser.url.host ?? "Browser"
        case .conversation(let conversation):
            guard let title = conversation.title, !title.isEmpty else { return "New conversation" }
            return title
        }
    }

    /// What to show for this tab, preferring a name the user chose.
    var displayTitle: String {
        customTitle ?? automaticDisplayTitle
    }
}
