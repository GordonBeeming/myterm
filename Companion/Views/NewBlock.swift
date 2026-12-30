import MyTermCore
import SwiftUI

/// The proportions of a pane's New block: conversation over terminal on the left 70%, browser on the
/// right 30%. Slices are listed in reading order.
struct NewBlockLayout: Layout {
    static let spacing: CGFloat = 8
    static let height: CGFloat = 136
    static let leadingShare: CGFloat = 0.7
    /// The smallest a slice may be in either direction, so each stays a comfortable target.
    static let minimumSlice: CGFloat = 44

    /// Without conversations the terminal takes the whole left column.
    let offersConversation: Bool
    /// At accessibility text sizes the columns are too narrow for their words, so the slices stack.
    let stacked: Bool

    var kinds: [RemoteTabKind] {
        offersConversation ? [.conversation, .terminal, .browser] : [.terminal, .browser]
    }

    /// One frame for each of `kinds`, with the origin at the block's top leading corner.
    func frames(width: CGFloat, rowHeight: CGFloat = NewBlockLayout.minimumSlice) -> [CGRect] {
        if stacked {
            return kinds.indices.map { index in
                CGRect(x: 0, y: CGFloat(index) * (rowHeight + Self.spacing), width: width, height: rowHeight)
            }
        }
        let columns = max(0, width - Self.spacing)
        let leading = (columns * Self.leadingShare).rounded()
        let trailing = CGRect(x: leading + Self.spacing, y: 0, width: columns - leading, height: Self.height)
        guard offersConversation else {
            return [CGRect(x: 0, y: 0, width: leading, height: Self.height), trailing]
        }
        let half = (Self.height - Self.spacing) / 2
        return [CGRect(x: 0, y: 0, width: leading, height: half),
                CGRect(x: 0, y: half + Self.spacing, width: leading, height: half),
                trailing]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        let height = frames(width: width, rowHeight: rowHeight(width: width, subviews: subviews)).map(\.maxY).max()
        return CGSize(width: width, height: height ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = frames(width: bounds.width, rowHeight: rowHeight(width: bounds.width, subviews: subviews))
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    /// Stacked rows grow with their text, all to the tallest.
    private func rowHeight(width: CGFloat, subviews: Subviews) -> CGFloat {
        guard stacked else { return Self.minimumSlice }
        let proposal = ProposedViewSize(width: width, height: nil)
        return subviews.map { $0.sizeThatFits(proposal).height }.reduce(Self.minimumSlice, max)
    }
}

/// The three ways to add a tab to a pane.
struct NewTabBlock: View {
    let paneNumber: Int
    let offersConversation: Bool
    let isDisabled: Bool
    let create: (RemoteTabKind) -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = NewBlockLayout(offersConversation: offersConversation,
                                    stacked: dynamicTypeSize.isAccessibilitySize)
        VStack(alignment: .leading, spacing: 6) {
            Text("New")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            layout {
                ForEach(layout.kinds, id: \.self, content: slice)
            }
        }
    }

    private func slice(_ kind: RemoteTabKind) -> some View {
        Button { create(kind) } label: {
            Group {
                // The browser slice is narrow and tall, so its icon sits above its words.
                if kind == .browser, !dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 6) {
                        Image(systemName: kind.companionSymbol).font(.title3)
                        Text(kind.newTitle).multilineTextAlignment(.center)
                    }
                } else {
                    Label(kind.newTitle, systemImage: kind.companionSymbol)
                }
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(.secondary, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
            }
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .accessibilityLabel("\(kind.newTitle) in pane \(paneNumber)")
        .disabled(isDisabled)
    }
}

extension RemoteTabKind {
    var companionSymbol: String {
        switch self {
        case .terminal: "terminal"
        case .browser: "globe"
        case .conversation: "bubble.left.and.bubble.right"
        }
    }

    var newTitle: String {
        switch self {
        case .terminal: "New terminal"
        case .browser: "New browser"
        case .conversation: "New conversation"
        }
    }
}
