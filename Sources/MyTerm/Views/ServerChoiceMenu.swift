import SwiftUI

/// One submenu per server, shown only when there is a server to choose.
struct ServerChoiceMenu<Items: View>: View {
    let title: String
    /// Optional so that the menu bar, which is built before the model is, can pass what it has
    /// and let this view notice when that changes.
    let model: AppModel?
    @ViewBuilder let items: (ServerTarget) -> Items

    var body: some View {
        let options = model?.serverChoice.options ?? []
        if !options.isEmpty {
            Menu(title) {
                ForEach(options) { option in
                    Menu(option.name) { items(.server(option.serverID)) }
                }
            }
        }
    }
}
