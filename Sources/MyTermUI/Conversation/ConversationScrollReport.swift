import Foundation

/// What the model is told about the transcript's position.
///
/// Rows that are not built yet have estimated heights, so the content's height changes as the person
/// scrolls. The model takes a steady height to mean that it was the person who moved, so without this
/// a scroll up through a long group would leave the transcript pinned and the next event would pull
/// it back down.
struct ConversationScrollReport {
    struct Position: Equatable {
        var offset: CGFloat
        var contentHeight: CGFloat
    }

    private var reported = Position(offset: 0, contentHeight: 0)
    private var seen: (position: Position, viewportHeight: CGFloat, rows: Int)?

    mutating func report(_ position: Position, viewportHeight: CGFloat, rows: Int) -> Position {
        let distance = position.contentHeight - position.offset - viewportHeight
        var report = position
        if let seen, seen.rows == rows, abs(seen.viewportHeight - viewportHeight) < 1,
           position.offset < seen.position.offset - 1,
           distance > seen.position.contentHeight - seen.position.offset - viewportHeight + 1 {
            // Up, and further from the end, with nothing added: the person did that.
            report.contentHeight = reported.contentHeight
            report.offset = min(position.offset, reported.contentHeight - viewportHeight - distance)
        }
        seen = (position, viewportHeight, rows)
        reported = report
        return report
    }
}

/// Holds the report between layout passes without redrawing anything when it changes.
@MainActor
final class ConversationScrollReporter {
    var report = ConversationScrollReport()
    var offset: CGFloat = 0
    var isChecking = false
}
