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

    private var serverName: String { tab.serverID.map { model.remotePanes.name(of: $0) } ?? "this Mac" }

    var body: some View {
        content
            // A click anywhere in the pane selects it, as it does in a terminal or browser pane.
            .simultaneousGesture(TapGesture().onEnded { select() })
            .sheet(item: Binding(
                get: { model.serverFolderPicks.request.flatMap { $0.paneID == pane.paneID ? $0 : nil } },
                set: { if $0 == nil { model.serverFolderPicks.finish(nil) } }
            )) { request in
                ServerFolderSheet(request: request) { model.serverFolderPicks.finish($0) }
            }
    }

    @ViewBuilder private var content: some View {
        if !model.isConversationServerKnown(tab.serverID) {
            ContentUnavailableView(
                "\(serverName) is not connected", systemImage: "network.slash",
                description: Text("This conversation is paused. It carries on when the server is back."))
        } else if pane.baseFolder.isEmpty, pane.conversationID == nil {
            chooseFolder
        } else {
            let conversation = model.conversationViewModel(for: pane, workspaceID: workspaceID)
            ConversationView(model: conversation, isPaneFocused: isFocused, onFocus: select)
                // The model changes when a paired Companion binds the tab to another conversation.
                .id(ObjectIdentifier(conversation))
        }
    }

    private var chooseFolder: some View {
        ContentUnavailableView {
            Label("Choose a folder", systemImage: "folder")
        } description: {
            Text("The conversation starts in a folder on \(serverName).")
        } actions: {
            Button("Choose Folder") {
                select()
                Task { await model.chooseFirstConversationFolder(paneID: pane.paneID) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func select() {
        model.focusPane(
            workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tab.id, paneID: pane.paneID,
            focusContent: false)
    }
}
