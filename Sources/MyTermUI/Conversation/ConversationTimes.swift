import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The time beside each part of a conversation, shown and hidden for all of them at once.
enum ConversationTimes {
    static let settingKey = "conversationShowsTimes"
    static let missing = "No time was kept for this"

    /// The clock for today, with the date above it for any other day.
    static func lines(_ time: Date, now: Date = .now, calendar: Calendar = .current) -> [String] {
        let clock = time.formatted(date: .omitted, time: .shortened)
        guard !calendar.isDate(time, inSameDayAs: now) else { return [clock] }
        return [time.formatted(.dateTime.day().month(.abbreviated)), clock]
    }
}

/// Where a row's time goes. An entry made of several rows says its time once, on the first.
enum ConversationTimePlace: Equatable {
    /// The time is as tall as it needs to be.
    case own
    /// The time hangs down beside the rows that follow, without making this one taller.
    case over
    /// Only the room for it.
    case none

    static func of(_ row: ConversationTranscriptRow) -> ConversationTimePlace {
        if !row.startsEntry { return .none }
        return row.endsEntry ? .own : .over
    }
}

struct ConversationTimedRow<Content: View>: View {
    let time: Date?
    let showsTime: Bool
    var place = ConversationTimePlace.own
    @ViewBuilder let content: Content
    @ScaledMetric(relativeTo: .body) private var width: CGFloat = 58

    var body: some View {
        HStack(alignment: .top, spacing: showsTime ? Theme.Spacing.md : 0) {
            if showsTime {
                column
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
            content.frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var column: some View {
        if place == .none {
            Color.clear.frame(width: width, height: 0)
        } else {
            label
                .frame(width: width, alignment: .leading)
                .padding(.top, Theme.Spacing.sm)
                // Its own height, whatever the row's, or it would shrink to fit.
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: place == .over ? 0 : nil, alignment: .top)
        }
    }

    @ViewBuilder private var label: some View {
        if let time {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(ConversationTimes.lines(time), id: \.self) { Text($0) }
            }
            .conversationFont(ConversationMetrics.caption)
            .monospacedDigit()
            .foregroundStyle(Theme.textTertiary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .help(time.formatted(date: .complete, time: .standard))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(time.formatted(date: .abbreviated, time: .shortened))
        } else {
            Text("–")
                .conversationFont(ConversationMetrics.caption)
                .foregroundStyle(Theme.textTertiary)
                .help(ConversationTimes.missing)
                .accessibilityLabel(ConversationTimes.missing)
        }
    }
}

struct ConversationTimesButton: View {
    @AppStorage(ConversationTimes.settingKey) private var showsTimes = false

    var body: some View {
        Button { showsTimes.toggle() } label: {
            Image(systemName: showsTimes ? "clock.fill" : "clock")
                .conversationFont(ConversationMetrics.small)
                .foregroundStyle(showsTimes ? Theme.textPrimary : Theme.textSecondary)
                .frame(minWidth: ConversationMetrics.target, minHeight: ConversationMetrics.target)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(showsTimes ? "Hide times" : "Show times")
        .accessibilityLabel("Times")
        .accessibilityValue(showsTimes ? "Shown" : "Hidden")
    }
}

#if os(macOS)
/// Scrolling sideways over the conversation: to the right brings the times out, back hides them.
struct ConversationSidewaysScroll: NSViewRepresentable {
    let show: (Bool) -> Void

    func makeNSView(context: Context) -> Watcher { Watcher() }
    func updateNSView(_ view: Watcher, context: Context) { view.show = show }
    static func dismantleNSView(_ view: Watcher, coordinator: ()) { view.stop() }

    /// One scroll, from the first movement until the fingers lift, decides at most once.
    struct Gesture {
        private static let distance: CGFloat = 30
        /// A wheel has no beginning or end, so a pause stands for one.
        private static let pause: TimeInterval = 0.3
        private var travelled = CGSize.zero
        private var last: TimeInterval = 0
        private var decided = false

        /// Whether the times are to be shown, once the scroll has gone far enough sideways.
        mutating func moved(_ delta: CGSize, begins: Bool, at time: TimeInterval) -> Bool? {
            if begins || time - last > Self.pause { self = Gesture() }
            last = time
            travelled.width += delta.width
            travelled.height += abs(delta.height)
            guard !decided, abs(travelled.width) >= Self.distance,
                  abs(travelled.width) > travelled.height * 2 else { return nil }
            decided = true
            return travelled.width > 0
        }
    }

    final class Watcher: NSView {
        var show: ((Bool) -> Void)?
        private var monitor: Any?
        private var gesture = Gesture()

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                MainActor.assumeIsolated { self?.take(event) }
                return event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func take(_ event: NSEvent) {
            // What rolls on after the fingers lift is not another scroll.
            guard event.window === window, event.momentumPhase.isEmpty,
                  !isHiddenOrHasHiddenAncestor, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
            let delta = CGSize(width: event.scrollingDeltaX * scale, height: event.scrollingDeltaY * scale)
            guard let shows = gesture.moved(delta, begins: event.phase == .began, at: event.timestamp),
                  !isOverSomethingWide(event.locationInWindow) else { return }
            show?(shows)
        }

        /// A wide table or code block scrolls sideways itself.
        private func isOverSomethingWide(_ point: NSPoint) -> Bool {
            guard let content = window?.contentView else { return false }
            var view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
            while let current = view {
                if let scroll = current as? NSScrollView, let document = scroll.documentView,
                   document.frame.width > scroll.contentSize.width + 1 { return true }
                view = current.superview
            }
            return false
        }
    }
}
#endif
