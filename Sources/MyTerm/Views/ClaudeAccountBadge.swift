import MyTermCore
import MyTermUI
import SwiftUI

/// Names the Claude account a workspace's Claude Code runs as, beside its agent icon.
struct ClaudeAccountBadge: View {
    let account: ClaudeAccount
    /// The name the settings chose: the organization or the profile folder.
    let label: String

    var body: some View {
        BadgeWidth {
            Text(label)
                .font(Theme.Font.ui(10.5, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule(style: .continuous).fill(.quaternary))
                .fixedSize(horizontal: false, vertical: true)
        }
        .help("Claude Code as \(account.detail)")
        .accessibilityHidden(true)
    }

    /// Cap the proposal so short labels can report their natural width to the row.
    private struct BadgeWidth: Layout {
        private let maximumWidth: CGFloat = 120

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            subviews[0].sizeThatFits(ProposedViewSize(
                width: min(proposal.width ?? maximumWidth, maximumWidth),
                height: proposal.height
            ))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }
}
