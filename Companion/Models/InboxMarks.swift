import Foundation
import MyTermCore
import Observation

/// Inbox rows the person read or swiped away. A mark ends when the agent does something new.
@MainActor
@Observable
final class InboxMarks {
    /// The one every window shares, kept between launches. A finished turn stays finished on its
    /// server, so forgetting these would make all of them look new each time the app opens.
    static let saved = InboxMarks(defaults: .standard)
    static let storageKey = "inboxMarks"

    /// What the tab's agent was doing when the row was marked, and since when.
    private struct Mark: Codable, Equatable {
        let activity: AgentActivity?
        let date: Date?

        init(_ tab: RemoteTabProjection) {
            activity = tab.agentActivity
            date = tab.agentActivityDate
        }

        func applies(to tab: RemoteTabProjection) -> Bool {
            if (tab.agentActivityDate ?? .distantPast) > (date ?? .distantPast) { return false }
            switch tab.agentActivity {
            case .ready, .exited, nil: return true
            case .working, .finished, .awaitingInput: return tab.agentActivity == activity
            }
        }
    }

    private struct Saved: Codable, Equatable {
        var read: [UUID: Mark] = [:]
        var dismissed: [UUID: Mark] = [:]
        /// Turns that ended before this device first looked are not news to it.
        var since: Date?
    }

    private var marks: Saved {
        didSet { if marks != oldValue { save() } }
    }
    @ObservationIgnored private let defaults: UserDefaults?

    /// Without `defaults` the marks last as long as this does.
    init(defaults: UserDefaults? = nil, now: Date = .now) {
        self.defaults = defaults
        guard let defaults else {
            marks = Saved()
            return
        }
        if let data = defaults.data(forKey: Self.storageKey),
           let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            marks = saved
        } else {
            marks = Saved(since: now)
            save()
        }
    }

    func markRead(_ tab: RemoteTabProjection) { marks.read[tab.id.rawValue] = Mark(tab) }
    func dismiss(_ tab: RemoteTabProjection) { marks.dismissed[tab.id.rawValue] = Mark(tab) }

    func isRead(_ tab: RemoteTabProjection) -> Bool {
        if tab.agentActivity == .finished, let since = marks.since, let date = tab.agentActivityDate, date < since {
            return true
        }
        return marks.read[tab.id.rawValue]?.applies(to: tab) == true
    }

    func isDismissed(_ tab: RemoteTabProjection) -> Bool {
        marks.dismissed[tab.id.rawValue]?.applies(to: tab) == true
    }

    func prune(_ tabs: [RemoteTabProjection]) {
        let byID = Dictionary(tabs.map { ($0.id.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
        var kept = marks
        kept.read = kept.read.filter { id, mark in byID[id].map(mark.applies) ?? false }
        kept.dismissed = kept.dismissed.filter { id, mark in byID[id].map(mark.applies) ?? false }
        if kept != marks { marks = kept }
    }

    /// For when the account goes, and its tabs with it.
    func clear() {
        marks.read = [:]
        marks.dismissed = [:]
    }

    private func save() {
        guard let defaults else { return }
        do {
            defaults.set(try JSONEncoder().encode(marks), forKey: Self.storageKey)
        } catch {
            Task {
                await DiagnosticsLog.shared.record(category: "inbox", "marks not saved",
                                                   detail: error.localizedDescription)
            }
        }
    }
}
