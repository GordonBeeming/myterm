import Foundation

/// A report from the Program Status Protocol, OSC 7501.
///
/// A program sends `ESC ]7501;? ESC \` once at startup. It reports its status only if the terminal
/// answers with an OSC 7501 reply whose data starts with `?`. Each report is a `:`-separated list
/// of `key=value` fields, for example `state=working:app=claude-code:msg=<base64>`. A report with an
/// `id` describes a child, such as a background task or a subagent, and not the program itself.
public struct ProgramStatusReport: Equatable, Sendable {
    public enum State: String, Sendable {
        case idle, working, done, blocked, error
        /// The program left, or the child with this report's `id` ended.
        case clear
    }

    public static let oscCode = 7501
    /// The Mac setting that lets MyTerm answer the probe. Programs probe once at startup, so a
    /// change applies to programs started after it.
    public static let settingKey = "readsProgramStatus"
    /// The states and blocked kinds MyTerm understands, sent as the answer to a probe.
    public static let probeReply = "\u{1B}]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\u{1B}\\"
    /// Programs limit their own text fields. These limits only stop a damaged stream from growing.
    static let maximumPayloadBytes = 8192
    static let maximumMessageCharacters = 2048
    static let maximumTitleCharacters = 192

    public let state: State
    public let app: String?
    public let id: String?
    /// Why a blocked program waits: `permission`, `question` or `auth`.
    public let kind: String?
    public let progress: Int?
    public let title: String?
    /// One line about the current work, or about the result of the last turn.
    public let message: String?

    public var isChild: Bool { id != nil }

    public init(state: State, app: String? = nil, id: String? = nil, kind: String? = nil,
                progress: Int? = nil, title: String? = nil, message: String? = nil) {
        self.state = state
        self.app = app
        self.id = id
        self.kind = kind
        self.progress = progress
        self.title = title
        self.message = message
    }

    /// True for the probe a program sends to learn whether the terminal reads its reports.
    public static func isProbe(_ payload: String) -> Bool {
        payload.hasPrefix("?")
    }

    public init?(payload: String) {
        guard payload.utf8.count <= Self.maximumPayloadBytes, !Self.isProbe(payload) else { return nil }
        var fields: [String: String] = [:]
        for field in payload.split(separator: ":", omittingEmptySubsequences: true) {
            guard let equals = field.firstIndex(of: "=") else { continue }
            fields[String(field[..<equals])] = String(field[field.index(after: equals)...])
        }
        guard let state = fields["state"].flatMap(State.init(rawValue:)) else { return nil }
        self.init(
            state: state,
            app: fields["app"].flatMap { $0.isEmpty ? nil : $0 },
            id: fields["id"].flatMap { $0.isEmpty ? nil : $0 },
            kind: fields["kind"].flatMap { $0.isEmpty ? nil : $0 },
            progress: fields["progress"].flatMap(Int.init).map { min(100, max(0, $0)) },
            title: Self.decodedText(fields["title"], limit: Self.maximumTitleCharacters),
            message: Self.decodedText(fields["msg"], limit: Self.maximumMessageCharacters)
        )
    }

    /// Text arrives as base64 UTF-8. Control characters become spaces, so the text stays one line
    /// and cannot carry escape sequences into a label.
    private static func decodedText(_ value: String?, limit: Int) -> String? {
        guard let value, let data = Data(base64Encoded: value),
              let text = String(data: data, encoding: .utf8) else { return nil }
        let line = String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        })).trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : String(line.prefix(limit))
    }

    /// The line an inbox shows for this report, or nil when the line must go.
    ///
    /// Only the program's own record changes the line. A child report says nothing about the
    /// program's current work, and a program that is idle or gone has no current work.
    public func statusLine(replacing current: String?) -> String? {
        guard !isChild else { return current }
        switch state {
        case .working, .blocked, .done, .error: return message
        case .idle, .clear: return nil
        }
    }
}

extension ProgramStatusReport {
    /// The agent name hooks use for the program that sent this report, when MyTerm knows it.
    public var agentName: String? {
        app == "claude-code" ? AgentIdentity.claude.rawValue : nil
    }

    /// The activity this report proves, when it differs from what the tab last showed.
    ///
    /// Hooks and these reports describe the same agent. A report corrects the tab only where the
    /// hooks are silent: a permission prompt, an answered prompt, or an interrupted turn. `done` and
    /// `idle` count only after work, so a resumed conversation does not look newly finished.
    public func correctedActivity(after lastKnown: AgentActivity?) -> AgentActivity? {
        guard !isChild, agentName != nil else { return nil }
        let wasBusy = lastKnown == .working || lastKnown == .awaitingInput
        let activity: AgentActivity?
        switch state {
        case .working: activity = .working
        case .blocked: activity = .awaitingInput
        case .done, .error: activity = wasBusy ? .finished : nil
        case .idle: activity = wasBusy ? .ready : nil
        case .clear: activity = nil
        }
        return activity == lastKnown ? nil : activity
    }
}
