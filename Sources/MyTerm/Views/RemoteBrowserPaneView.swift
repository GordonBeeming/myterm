import MyTermCore
import SwiftUI

/// A browser tab of another of the account's servers.
struct RemoteBrowserPaneView: View {
    let model: AppModel
    let workspaceID: WorkspaceID
    let tabGroupID: TabGroupID
    let tab: MyTermCore.Tab
    let browser: BrowserSession
    let closeLabel: String
    let isFocused: Bool

    var body: some View {
        BrowserTabView(model: model, workspaceID: workspaceID, tabGroupID: tabGroupID, tab: tab,
                       browser: browser, closeLabel: closeLabel, isFocused: isFocused)
    }
}
