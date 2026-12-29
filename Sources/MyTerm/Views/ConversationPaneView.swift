import MyTermCore
import MyTermUI
import SwiftUI

struct ConversationPaneView: View {
    let model: AppModel
    let workspaceID: WorkspaceID
    let tabGroupID: TabGroupID
    let tab: MyTermCore.Tab
    let pane: ConversationPaneSession
    let isFocused: Bool

    var body: some View {
        ConversationView(
            model: model.conversationViewModel(for: pane, workspaceID: workspaceID),
            isPaneFocused: isFocused,
            onFocus: select
        )
        // A click anywhere in the pane selects it, as it does in a terminal or browser pane.
        .simultaneousGesture(TapGesture().onEnded { select() })
        .id(pane.paneID)
    }

    func select() {
        model.focusPane(
            workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tab.id, paneID: pane.paneID,
            focusContent: false)
    }
}
