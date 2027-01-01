import Foundation
import MyTermCore

/// The words the conversation views use, kept in one place so a tab, a list row and the pane agree.
public enum ConversationWording {
    /// Said under a conversation list the server had to cut short.
    public static let olderConversationsNotShown = "Older conversations are not shown"

    public static func agentName(_ agent: ConversationAgent) -> String {
        switch agent {
        case .claude: "Claude"
        case .codex: "Codex"
        case .grok: "Grok"
        case .scripted: "Scripted agent"
        case .other(let value): value.capitalized
        }
    }

    /// The kind a state is shown as. A wait that blocks nothing, a finished turn's, reads as idle,
    /// unless the agent has work running in the background.
    public static func shownKind(_ state: ConversationState) -> ConversationStateKind {
        if state.worksInBackground { return .working }
        // Nothing carries on until the person writes, so it is not idle.
        if state.couldNotResume { return .waiting }
        return state.kind == .waiting && !state.needsPerson ? .idle : state.kind
    }

    public static func stateTitle(_ state: ConversationState) -> String {
        switch shownKind(state) {
        case .working: "Working"
        case .waiting: "Waiting for you"
        case .idle: "Idle"
        case .other(let value): value.capitalized
        }
    }

    /// What it is working on, or what it is waiting for.
    public static func stateDetail(_ state: ConversationState) -> String? {
        switch shownKind(state) {
        case .working:
            return state.worksInBackground ? backgroundCount(state.background) : state.headline
        case .waiting:
            if state.couldNotResume { return state.headline }
            guard let waitingFor = state.waitingFor else { return nil }
            return switch waitingFor {
            case .permission: "a permission"
            case .question: "a question"
            case .review: "a review"
            case .message: "your reply"
            // A reason this version has no words for is left unsaid.
            case .other: nil
            }
        case .idle, .other:
            return nil
        }
    }

    public static func stateDescription(_ state: ConversationState) -> String {
        [stateTitle(state), stateDetail(state)].compactMap { $0 }.joined(separator: " · ")
    }

    /// The one line MyTerm's own message is folded into.
    public static func myTermNoteTitle(_ delivery: ConversationDelivery) -> String {
        switch delivery {
        case .undelivered: "MyTerm tried to resume this session. Not delivered."
        case .uncertain: "MyTerm tried to resume this session. It may not have arrived."
        default: "MyTerm resumed this session"
        }
    }

    public static func backgroundCount(_ tasks: [ConversationBackgroundTask]) -> String {
        "\(tasks.count) in background"
    }

    public static func backgroundKind(_ kind: ConversationBackgroundKind) -> String {
        switch kind {
        case .command: "Command"
        case .agent: "Subagent"
        case .other: "Background task"
        }
    }

    public static func backgroundTitle(_ task: ConversationBackgroundTask) -> String {
        task.title.isEmpty ? backgroundKind(task.kind) : task.title
    }

    public static func authorLabel(_ author: ConversationAuthor) -> String {
        [author.account, author.name].compactMap { $0 }.joined(separator: " · ")
    }

    /// nil when there is nothing to say: the message arrived.
    public static func deliveryLabel(_ delivery: ConversationDelivery) -> String? {
        switch delivery {
        case .delivered: nil
        case .queued: "Queued · sends when this step finishes"
        case .steering: "Steering · read at the next step"
        case .sending: "Sending…"
        case .undelivered: "Not delivered"
        case .uncertain: "May not have been delivered. Check the conversation first."
        case .other(let value): value.capitalized
        }
    }

    public static func catalogueSource(_ entry: ConversationCatalogueEntry) -> String {
        let source = switch entry.source {
        case .builtin: "built in"
        case .project: "project"
        case .user: "yours"
        case .plugin: entry.plugin ?? "plugin"
        case .other(let value): value
        }
        return entry.enabled ? source : "\(source) · off"
    }

    public static func permissionsName(_ permissions: ConversationPermissions) -> String {
        switch permissions {
        case .ask: "ask"
        case .plan: "plan"
        case .skip: "auto"
        case .full: "full access"
        case .other(let value): value
        }
    }

    /// What a level means, where its name does not say enough. The same level behaves
    /// differently on each agent.
    public static func permissionsCaption(_ permissions: ConversationPermissions,
                                          agent: ConversationAgent? = nil) -> String? {
        switch (permissions, agent) {
        case (.skip, .claude?): "Claude decides what needs your approval"
        case (.skip, .codex?): "No prompts, writes limited to the project"
        case (.skip, .grok?): "Grok decides what needs your approval"
        case (.full, .grok?): "Grok approves tools automatically"
        case (.full, .claude?): "No prompts at all"
        case (.full, _): "No sandbox, no prompts"
        default: nil
        }
    }

    public static func settingsNote(_ note: ConversationSettingsNote) -> String {
        var sentences: [String] = []
        if let model = note.change.model { sentences.append("Model changed to \(model).") }
        if let reasoning = note.change.reasoning { sentences.append("Reasoning changed to \(reasoning).") }
        if let permissions = note.change.permissions {
            sentences.append("Permissions changed to \(permissionsName(permissions)).")
        }
        if note.losesCache, note.change.model != nil || note.change.reasoning != nil {
            sentences.append("The agent's cache starts again.")
        }
        return sentences.joined(separator: " ")
    }

    public static func duration(milliseconds: Int) -> String {
        if milliseconds > 0, milliseconds < 1000 { return "<1s" }
        let seconds = max(0, milliseconds) / 1000
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    }

    public static func toolCalls(_ count: Int) -> String {
        count == 1 ? "1 tool call" : "\(count) tool calls"
    }

    /// The first line of `text`, short enough to lay out. A command can run to many kilobytes, and
    /// a row shows one line of it with the middle left out.
    static func oneLine(_ text: String, limit: Int = 600) -> String {
        let end = text.utf8.firstIndex { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") } ?? text.endIndex
        let line = text[..<end]
        guard line.utf8.count > limit else { return String(line) }
        return "\(line.prefix(limit / 2))…\(line.suffix(limit / 2))"
    }

    public static func workSummary(_ group: ConversationWorkGroup) -> String {
        var parts: [String] = []
        if group.isRunning {
            parts.append(group.headline.map { oneLine($0) } ?? "Working")
        } else {
            let verb = switch group.status {
            case .failed: "Failed"
            case .interrupted: "Stopped"
            default: !group.items.isEmpty && group.items.allSatisfy { $0.kind == .thinking } ? "Thought" : "Worked"
            }
            if let duration = group.durationMs {
                let preposition = group.status == .completed || group.status == nil ? "for" : "after"
                parts.append("\(verb) \(preposition) \(self.duration(milliseconds: duration))")
            } else {
                parts.append(verb)
            }
        }
        if group.toolCalls > 0 { parts.append(toolCalls(group.toolCalls)) }
        if let total = group.turnDurationMs {
            parts.append("\(duration(milliseconds: total)) total")
        }
        return parts.joined(separator: " · ")
    }

    public static func folderName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }
}
