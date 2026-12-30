import MyTermCore
import SwiftUI

extension EnvironmentValues {
    @Entry var conversationIsCompact = false
}

enum ConversationMetrics {
    #if os(iOS)
    static let body: CGFloat = 15
    static let small: CGFloat = 13
    static let caption: CGFloat = 12
    static let target: CGFloat = 44
    #else
    static let body: CGFloat = 13
    static let small: CGFloat = 12
    static let caption: CGFloat = 11
    static let target: CGFloat = 24
    #endif
    static let column: CGFloat = 720
    static let compactWidth: CGFloat = 500
    static let sidePanel: CGFloat = 300
    static let narrowestSidePanel: CGFloat = 220
    static let narrowestColumn: CGFloat = 320
    static let sidePanelStep: CGFloat = 20
    static let bubbleShare: CGFloat = 0.7
    /// What the state line keeps of the shared row: its label and timer.
    static let stateLineReserve: CGFloat = 140
    static let backgroundReserve: CGFloat = 130
    #if os(iOS)
    static let resizeHandle: CGFloat = 24
    #else
    static let resizeHandle: CGFloat = 8
    #endif
}

extension EnvironmentValues {
    /// The widest the person's own messages go; nil lets them take the row.
    @Entry var conversationBubbleWidth: CGFloat?
}

/// The Theme font at a size that follows Dynamic Type.
private struct ConversationFont: ViewModifier {
    let size: CGFloat
    let weight: Font.Weight
    let mono: Bool
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    func body(content: Content) -> some View {
        content.font(font)
    }

    private var font: Font {
        let plain = mono ? Theme.Font.mono(size, weight: weight) : Theme.Font.ui(size, weight: weight)
        // A bundled custom font already scales; the system fallback at a fixed size does not.
        let fallback = Font.system(size: size, weight: weight, design: mono ? .monospaced : .default)
        let plainFallback = Font.system(size: size, weight: weight)
        guard plain == fallback || plain == plainFallback else { return plain }
        return .system(size: size * scale, weight: weight, design: mono ? .monospaced : .default)
    }
}

extension View {
    func conversationFont(_ size: CGFloat = ConversationMetrics.body, weight: Font.Weight = .regular,
                          mono: Bool = false) -> some View {
        modifier(ConversationFont(size: size, weight: weight, mono: mono))
    }

    /// A flat rounded surface with a hairline.
    func conversationCard(radius: CGFloat = Theme.Radius.card, fill: Color = .clear,
                          border: Color = Theme.hairlineStrong) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(border, lineWidth: 1))
    }
}

struct ConversationButtonStyle: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .conversationFont(weight: .medium)
            .foregroundStyle(!isEnabled ? Theme.textDisabled : prominent ? Theme.onAccent : Theme.textPrimary)
            .padding(.horizontal, Theme.Spacing.lg)
            .frame(minHeight: max(28, ConversationMetrics.target))
            .background(prominent && isEnabled ? Theme.accent : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control)
                .strokeBorder(prominent && isEnabled ? Theme.accent : Theme.hairlineStrong, lineWidth: 1))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Rectangle())
    }
}

struct ConversationChipLabel: View {
    var symbol: String?
    var caption: String?
    var value: String
    var showsChevron = false
    var filled = true
    /// Colours the whole chip, for a choice that needs noticing.
    var tint: Color?

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            if let symbol {
                Image(systemName: symbol)
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityHidden(true)
            }
            if let caption {
                Text(caption).foregroundStyle(Theme.textTertiary)
            }
            Text(value).foregroundStyle(tint ?? (filled ? Theme.textPrimary : Theme.textSecondary))
            if showsChevron {
                Image(systemName: "chevron.down")
                    .imageScale(.small)
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityHidden(true)
            }
        }
        .conversationFont(ConversationMetrics.small)
        .lineLimit(1)
        .padding(.horizontal, filled ? Theme.Spacing.md : 0)
        .frame(minHeight: ConversationMetrics.target)
        .background(tint?.opacity(0.12) ?? (filled ? Theme.controlFill : Color.clear),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
        .contentShape(Rectangle())
    }
}

/// Lays chips out left to right, wrapping onto new lines.
struct ConversationFlowLayout: Layout {
    var spacing = Theme.Spacing.sm

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = frames(width: proposal.width ?? .infinity, subviews: subviews)
        return CGSize(width: proposal.width ?? frames.map(\.maxX).max() ?? 0,
                      height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, frames(width: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var origin = CGPoint.zero
        var rowHeight: CGFloat = 0
        return subviews.map { subview in
            var size = subview.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if origin.x > 0, origin.x + size.width > width {
                origin = CGPoint(x: 0, y: origin.y + rowHeight + spacing)
                rowHeight = 0
            }
            let frame = CGRect(origin: origin, size: size)
            origin.x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            return frame
        }
    }
}
