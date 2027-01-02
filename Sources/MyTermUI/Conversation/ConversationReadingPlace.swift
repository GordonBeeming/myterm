import SwiftUI

/// Names a whole entry to the scroll view; its rows go by their own ids.
struct ConversationEntryPlace: Hashable {
    let id: String
}

extension ArraySlice where Element == ConversationTranscriptRow {
    var place: ConversationEntryPlace { ConversationEntryPlace(id: first?.id ?? "") }
}

/// Where the entries on screen are, to put one back where it was when others come in above it.
@MainActor
final class ConversationReadingPlace {
    private var frames: [ConversationEntryPlace: CGRect] = [:]

    func note(_ frame: CGRect, of place: ConversationEntryPlace) { frames[place] = frame }
    func forget(_ place: ConversationEntryPlace) { frames[place] = nil }

    /// An entry on screen, and the point of it that is as far down the view as it is down the entry,
    /// which is how a scroll view is told where to put something.
    func anchor(viewportHeight: CGFloat) -> (place: ConversationEntryPlace, point: UnitPoint)? {
        let candidates = frames.compactMap { place, frame -> (ConversationEntryPlace, CGFloat, CGFloat)? in
            guard frame.maxY > 0, frame.minY < viewportHeight else { return nil }
            let room = viewportHeight - frame.height
            guard abs(room) > 1 else { return nil }
            return (place, frame.minY / room, abs(frame.minY))
        }
        // Outside 0...1 the point is not on the entry, which a scroll view does not promise to take.
        let best = candidates.filter { (0...1).contains($0.1) }.min { $0.2 < $1.2 }
            ?? candidates.min { $0.2 < $1.2 }
        return best.map { ($0.0, UnitPoint(x: 0, y: $0.1)) }
    }
}

struct ConversationPlaceNoting: ViewModifier {
    let reading: ConversationReadingPlace
    let place: ConversationEntryPlace
    let space: String

    func body(content: Content) -> some View {
        content
            .background(GeometryReader { geometry in
                Color.clear.onChange(of: geometry.frame(in: .named(space)), initial: true) { _, frame in
                    reading.note(frame, of: place)
                }
            })
            .onDisappear { reading.forget(place) }
    }
}
