import MyTermCore
import SwiftUI

/// Context, folders, worktree, branch, model and reasoning on one line. What does not fit moves
/// into a menu at the end, the working folder last of all.
struct ConversationStatusStrip: View {
    let status: ConversationStatus
    /// Where the conversation was started from.
    let origin: String?
    /// Where the agent is working, which a setup script can move to a worktree.
    let folder: String?
    /// nil where there is no terminal to open, and folders are then plain text.
    let openTerminal: (@MainActor (String) -> Void)?

    enum Item: Hashable {
        case context(Int)
        case origin(String)
        case folder(String, isWorktree: Bool)
        case worktree(String)
        case branch(String)
        case model(String)
        case reasoning(String)

        var symbol: String {
            switch self {
            case .context: "gauge.medium"
            case .origin: "folder"
            case .folder(_, let isWorktree): isWorktree ? "square.stack.3d.up" : "folder"
            case .worktree: "square.stack.3d.up"
            case .branch: "arrow.triangle.branch"
            case .model: "cpu"
            case .reasoning: "brain"
            }
        }

        var text: String {
            switch self {
            case .context(let percent): "\(percent)% context"
            case .origin(let path), .folder(let path, _): ConversationWording.folderName(path)
            case .worktree(let text), .branch(let text), .model(let text), .reasoning(let text): text
            }
        }

        /// The full value, for a tooltip.
        var help: String {
            switch self {
            case .context(let percent): "Context \(percent)% full"
            case .origin(let path): "Where this conversation started: \(path)"
            case .folder(let path, _): "Where the agent is working: \(path)"
            case .worktree(let name): "Worktree: \(name)"
            case .branch(let name): "Branch: \(name)"
            case .model(let name): "Model: \(name)"
            case .reasoning(let level): "Reasoning: \(level)"
            }
        }

        var path: String? {
            switch self {
            case .origin(let path), .folder(let path, _): path
            default: nil
            }
        }
    }

    /// In the order they are shown.
    static func items(_ status: ConversationStatus, origin: String?, folder: String?) -> [Item] {
        var items: [Item] = []
        if let percent = contextPercent(status) { items.append(.context(percent)) }
        let folderName = folder.map(ConversationWording.folderName)
        // A checkout that is not a separate worktree reports the repository's own name.
        let worktree = status.worktree == status.repository ? nil : status.worktree
        if let folder {
            if let origin, !isSameFolder(origin, folder) { items.append(.origin(origin)) }
            items.append(.folder(folder, isWorktree: worktree != nil && worktree == folderName))
        }
        if let worktree, worktree != folderName { items.append(.worktree(worktree)) }
        if let branch = status.branch { items.append(.branch(branch)) }
        if let model = status.model { items.append(.model(model)) }
        if let reasoning = status.reasoning { items.append(.reasoning(reasoning)) }
        return items
    }

    private static func isSameFolder(_ first: String, _ second: String) -> Bool {
        URL(filePath: first).standardizedFileURL.pathComponents
            == URL(filePath: second).standardizedFileURL.pathComponents
    }

    /// What to show on the line, from everything down to a single item, with what each leaves out.
    static func layouts(_ items: [Item]) -> [(shown: [Item], omitted: [Item])] {
        // Lowest first: the folder the agent is working in is the last to go.
        func priority(_ item: Item) -> Int {
            switch item {
            case .origin: 0
            case .reasoning: 1
            case .model: 2
            case .branch: 3
            case .worktree: 4
            case .context: 5
            case .folder: 6
            }
        }
        let dropped = items.sorted { priority($0) < priority($1) }
        return (0..<items.count).map { count in
            let omitted = Set(dropped.prefix(count))
            return (items.filter { !omitted.contains($0) }, items.filter { omitted.contains($0) })
        }
    }

    static func contextPercent(_ status: ConversationStatus) -> Int? {
        guard let used = status.contextUsed, let window = status.contextWindow, window > 0 else { return nil }
        // Clamped before converting: an absurd count from the wire would not fit an Int.
        return Int(min(100, max(0, Double(used) / Double(window) * 100)).rounded())
    }

    var body: some View {
        let layouts = Self.layouts(Self.items(status, origin: origin, folder: folder))
        if !layouts.isEmpty {
            ViewThatFits(in: .horizontal) {
                ForEach(layouts.indices, id: \.self) { index in
                    row(layouts[index], fixed: index < layouts.count - 1)
                }
            }
            .conversationFont(ConversationMetrics.small)
            .foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ layout: (shown: [Item], omitted: [Item]), fixed: Bool) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            ForEach(layout.shown, id: \.self) { item in
                view(item)
            }
            if !layout.omitted.isEmpty { overflow(layout.omitted) }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .fixedSize(horizontal: fixed, vertical: false)
    }

    @ViewBuilder private func view(_ item: Item) -> some View {
        if let path = item.path, let openTerminal {
            Button { openTerminal(path) } label: { label(item) }
                .buttonStyle(ConversationFolderButtonStyle())
                .help(item.help)
                .accessibilityLabel("Open a terminal in \(item.text)")
                .accessibilityHint(item.help)
        } else {
            label(item)
                .help(item.help)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(item.help)
        }
    }

    private func label(_ item: Item) -> some View {
        HStack(spacing: Theme.Spacing.xs) {
            Image(systemName: item.symbol)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(true)
            if case .context(let percent) = item {
                Capsule()
                    .fill(Theme.controlFill)
                    .frame(width: 48, height: 4)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Theme.textSecondary).frame(width: 48 * CGFloat(percent) / 100)
                    }
            }
            Text(item.text).conversationFont(ConversationMetrics.small, mono: isMono(item))
        }
    }

    private func isMono(_ item: Item) -> Bool {
        switch item {
        case .worktree, .branch: true
        default: false
        }
    }

    private func overflow(_ items: [Item]) -> some View {
        Menu {
            ForEach(items, id: \.self) { item in
                if let path = item.path, let openTerminal {
                    Button { openTerminal(path) } label: { Label(item.help, systemImage: item.symbol) }
                } else {
                    Label(item.help, systemImage: item.symbol)
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(minWidth: ConversationMetrics.target, minHeight: ConversationMetrics.target)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More details")
    }
}

/// Plain text until pointed at or pressed, when it shows that it can be pressed.
private struct ConversationFolderButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Hovering(configuration: configuration)
    }

    private struct Hovering: View {
        let configuration: Configuration
        @State private var isHovered = false

        var body: some View {
            let isActive = isHovered || configuration.isPressed
            configuration.label
                .underline(isActive)
                .padding(.horizontal, Theme.Spacing.xs)
                .frame(minHeight: ConversationMetrics.target)
                .background(isActive ? Theme.controlFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }
    }
}
