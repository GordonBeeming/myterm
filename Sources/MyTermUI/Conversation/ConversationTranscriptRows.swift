import Foundation
import MyTermCore

/// What an opened row shows under itself.
struct ConversationDetailContent: Equatable {
    enum Body: Equatable {
        case loading
        case failed(String)
        case text(String)
    }

    var body: Body
    var more: String?
    var isCutByServer = false

    static func of(_ detail: ConversationItemDetail?, showsAll: Bool,
                   text: (ConversationItemDetailResult) -> ConversationDetailText) -> ConversationDetailContent {
        switch detail {
        case nil, .loading: return ConversationDetailContent(body: .loading)
        case .failed(let message): return ConversationDetailContent(body: .failed(message))
        case .loaded(let result, _):
            let text = text(result)
            let isPreview = !showsAll && text.more != nil
            let shown = isPreview ? text.preview : text.full.isEmpty ? "Nothing to show." : text.full
            return ConversationDetailContent(
                body: .text(shown), more: isPreview ? text.more : nil, isCutByServer: result.truncated)
        }
    }
}

/// One lazy row of the transcript. An open group is many of them, so that only what is on screen
/// is built.
struct ConversationTranscriptRow: Identifiable, Equatable {
    enum Part: Equatable {
        case entry(ConversationEntry)
        case group(id: String, summary: String, isOpen: Bool)
        case item(ConversationItemRow, isRunning: Bool, detail: ConversationDetailContent?)
        case needsYou(ConversationPrompt)
    }

    let id: String
    var part: Part
    var time: Date?
    /// The first and last row of one entry; a group's card has its corners there.
    var startsEntry = false
    var endsEntry = false

    /// The rows of each entry together.
    static func byEntry(_ rows: [ConversationTranscriptRow]) -> [ArraySlice<ConversationTranscriptRow>] {
        var entries: [ArraySlice<ConversationTranscriptRow>] = []
        var start = rows.startIndex
        for index in rows.indices where rows[index].endsEntry {
            entries.append(rows[start...index])
            start = index + 1
        }
        return entries
    }

    static func rows(_ entries: [ConversationEntry],
                     time: (ConversationEntry) -> Date?,
                     openGroups: Set<String>,
                     openItems: Set<String>,
                     prompt: (_ turn: String) -> ConversationPrompt?,
                     detail: (_ item: String) -> ConversationDetailContent) -> [ConversationTranscriptRow] {
        var rows: [ConversationTranscriptRow] = []
        rows.reserveCapacity(entries.count)
        for entry in entries {
            let first = rows.count
            let id = entry.id
            if case .work(let group) = entry {
                let isOpen = openGroups.contains(group.id)
                rows.append(.init(id: id, part: .group(
                    id: group.id, summary: ConversationWording.workSummary(group), isOpen: isOpen)))
                if isOpen {
                    for item in group.items {
                        rows.append(.init(id: "\(id)/item:\(item.id)", part: .item(
                            item, isRunning: group.isRunning,
                            detail: openItems.contains(item.id) ? detail(item.id) : nil)))
                    }
                    if group.isCurrent, let prompt = prompt(group.turn) {
                        rows.append(.init(id: "\(id)/needs-you", part: .needsYou(prompt)))
                    }
                }
            } else {
                rows.append(.init(id: id, part: .entry(entry)))
            }
            rows[first].time = time(entry)
            rows[first].startsEntry = true
            rows[rows.count - 1].endsEntry = true
        }
        return rows
    }
}
