import SwiftUI

/// One line of text that scrolls sideways when it is wider than its space, like a car stereo
/// shows a long song title. Text that fits does not move. With Reduce Motion on, a long line is
/// truncated instead.
public struct MarqueeText: View {
    private let text: String
    private let pointsPerSecond: Double
    private let gap: CGFloat = 32
    /// The line holds still at its start for this long in each cycle, so it can be read.
    private let pause: Double = 1.5
    @State private var textWidth: CGFloat = 0
    @State private var availableWidth: CGFloat = 0
    /// When the current cycle began. Each new line, and each new appearance, starts at the
    /// readable pause instead of part-way through a scroll.
    @State private var startDate = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(_ text: String, pointsPerSecond: Double = 30) {
        self.text = text
        self.pointsPerSecond = pointsPerSecond
    }

    private var scrolls: Bool { !reduceMotion && textWidth > availableWidth && availableWidth > 0 }

    public var body: some View {
        // The hidden copy sets the height and measures the space. The visible copy is drawn on top.
        Text(text).lineLimit(1).hidden()
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
            .overlay(alignment: .leading) {
                if scrolls {
                    TimelineView(.animation) { context in
                        HStack(spacing: gap) {
                            Text(text)
                            Text(text)
                        }
                        .fixedSize()
                        .offset(x: -offset(at: context.date.timeIntervalSince(startDate)))
                    }
                    // A fixed width, not a flexible frame: a flexible frame grows to the
                    // text's full width, and the text then draws past its capsule.
                    .frame(width: availableWidth, alignment: .leading)
                    .clipped()
                } else {
                    Text(text).lineLimit(1).truncationMode(.tail)
                }
            }
            .background(alignment: .leading) {
                Text(text).fixedSize().hidden()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
            }
            .onAppear { startDate = Date() }
            .onChange(of: text) { startDate = Date() }
            .onChange(of: scrolls) { startDate = Date() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
    }

    private func offset(at elapsed: TimeInterval) -> CGFloat {
        Self.offset(elapsed: elapsed, textWidth: textWidth, gap: gap, pause: pause,
                    pointsPerSecond: pointsPerSecond)
    }

    /// The scroll position `elapsed` seconds into the cycles: still for `pause`, then moving one
    /// copy and the gap to the left, then still again.
    static func offset(elapsed: TimeInterval, textWidth: CGFloat, gap: CGFloat, pause: Double,
                       pointsPerSecond: Double) -> CGFloat {
        let travel = Double(textWidth + gap) / pointsPerSecond
        let phase = max(0, elapsed).truncatingRemainder(dividingBy: travel + pause)
        return phase < pause ? 0 : CGFloat((phase - pause) * pointsPerSecond)
    }
}
