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
        let conversation = model.conversationViewModel(for: pane, workspaceID: workspaceID)
        ConversationView(
            model: conversation,
            isPaneFocused: isFocused,
            onFocus: select
        )
        // A click anywhere in the pane selects it, as it does in a terminal or browser pane.
        .simultaneousGesture(TapGesture().onEnded { select() })
        // The model changes when a paired Companion binds the tab to another conversation.
        .id(ObjectIdentifier(conversation))
    }

    func select() {
        model.focusPane(
            workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tab.id, paneID: pane.paneID,
            focusContent: false)
    }
}
