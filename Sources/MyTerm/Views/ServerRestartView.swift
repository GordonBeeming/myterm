import MyTermCore
import SwiftUI

/// What the restart window is showing.
enum ServerRestartScreen {
    case confirming(RestartInventory, legacyOwner: Bool, probing: Bool)
    case requesting
    case report(RestartReport, reconnecting: Bool, actionError: String?, actionInFlight: Bool)
}

struct ServerRestartActions {
    var dismissConfirmation: () -> Void = {}
    var confirm: () -> Void = {}
    var cancelWait: () -> Void = {}
    var restartNow: () -> Void = {}
    var show: (RestartTabRef) -> Void = { _ in }
    var canRetry: (RestartTabRef) -> Bool = { _ in false }
    var retry: (RestartTabRef) -> Void = { _ in }
    var retryServer: () -> Void = {}
    var done: () -> Void = {}
    var close: () -> Void = {}
}

/// The whole restart window body. The headline and buttons stay put and the list scrolls, so
/// neither is lost at the smallest window with many tabs.
struct ServerRestartView: View {
    let screen: ServerRestartScreen
    var actions = ServerRestartActions()
    var closeDisabled = false
    var olderVersions: OlderVersionsModel?
    @State private var showsAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Restart the local server").font(.title2)
            headline
            ScrollView {
                VStack(alignment: .leading, spacing: 8) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                buttons
            }
        }
        .padding(20)
        .frame(minWidth: 568, maxWidth: .infinity, minHeight: 300, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var headline: some View {
        switch screen {
        case .confirming:
            Label("Restart the local server?", systemImage: "arrow.clockwise.circle").font(.headline)
        case .requesting:
            ProgressView("Asking the local server to restart…").controlSize(.small)
        case .report(let report, _, _, _):
            HStack(spacing: 8) {
                if report.isFinished {
                    Image(systemName: report.problemCount == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(report.problemCount == 0 ? Color.green : .orange)
                        .accessibilityHidden(true)
                } else if case .serverFailed = report.stage {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).accessibilityHidden(true)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text(report.headline).font(.headline)
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private var content: some View {
        switch screen {
        case .confirming(let inventory, let legacyOwner, _):
            Text(legacyOwner
                ? "This local server is from an older release. Restarting stops every shell; MyTerm reopens your tabs and resumes agents itself."
                : "Restarting stops every shell. Your tabs and agents resume afterwards. The server first waits for agents that are working or waiting for you to finish.")
            unresumable(inventory.agents.filter { $0.problem != nil })
            Text("Running commands such as dev servers stop and don’t restart.")
                .font(.callout).foregroundStyle(.secondary)
            if let olderVersions {
                OlderVersionsView(model: olderVersions, show: actions.show)
            }
        case .requesting:
            EmptyView()
        case .report(let report, let reconnecting, let actionError, _):
            switch report.stage {
            case .waiting: waiting(report, reconnecting: reconnecting, actionError: actionError)
            case .restarting:
                Text("Every shell has stopped. Agents resume when the server is back.").foregroundStyle(.secondary)
            case .resuming: resuming(report)
            case .serverFailed(let reason):
                Text(reason).foregroundStyle(.red).textSelection(.enabled)
                Text("Shells may have stopped. Your tabs are kept and reconnect when the local server is back.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func waiting(_ report: RestartReport, reconnecting: Bool, actionError: String?) -> some View {
        if reconnecting {
            Text("Reconnecting to the local server…").font(.callout).foregroundStyle(.orange)
        }
        if let actionError {
            Text(actionError).font(.callout).foregroundStyle(.red).textSelection(.enabled)
        }
        ForEach(report.blockerRows) { row($0) }
        if report.unidentifiedBlockers > 0 {
            Text(report.blockerRows.isEmpty
                ? "\(RestartReport.agentCount(report.unidentifiedBlockers)) MyTerm can’t identify."
                : "and \(report.unidentifiedBlockers) more MyTerm can’t identify")
                .font(.callout).foregroundStyle(.secondary)
        }
        ForEach(report.connectingRows) { row($0) }
        unresumable(report.unresumable)
        Text("You can keep using MyTerm. Restart Now interrupts whatever is still working. Running commands such as dev servers stop and don’t restart.")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private func resuming(_ report: RestartReport) -> some View {
        let rows = report.resumeRows
        if report.isFinished {
            ForEach(rows.filter(\.needsSaying)) { row($0) }
            let quiet = rows.filter { !$0.needsSaying }
            if !quiet.isEmpty {
                DisclosureGroup("Show all", isExpanded: $showsAll) {
                    VStack(alignment: .leading, spacing: 8) { ForEach(quiet) { row($0) } }
                        .padding(.top, 6)
                }
            }
        } else {
            ForEach(rows) { row($0) }
        }
    }

    @ViewBuilder private func unresumable(_ agents: [RestartExpectedAgent]) -> some View {
        if !agents.isEmpty {
            Label("\(RestartReport.agentCount(agents.count)) can’t be resumed", systemImage: "exclamationmark.triangle")
                .font(.headline).foregroundStyle(.orange)
            ForEach(agents, id: \.tab.tabID) { agent in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        name(agent.tab)
                        Text("\(agent.agent.displayName) · \(agent.problem?.warning ?? "")")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(agent.tab.workspaceName), \(agent.tab.tabName), \(agent.agent.displayName). \(agent.problem?.warning ?? "")")
                    Spacer()
                    Button("Show") { actions.show(agent.tab) }
                }
            }
        }
    }

    private func name(_ tab: RestartTabRef) -> some View {
        Text("\(tab.workspaceName) / \(tab.tabName)")
            .lineLimit(1)
            .truncationMode(.middle)
            .help("\(tab.workspaceName) / \(tab.tabName)")
    }

    private func row(_ row: RestartRow) -> some View {
        let status = RestartRowText(row)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: status.symbol).foregroundStyle(status.color).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    name(row.tab)
                    Text(status.detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Text(status.word).font(.callout).foregroundStyle(status.color).fixedSize()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status.sentence)
            if row.state != .back {
                Button("Show") { actions.show(row.tab) }
            }
            if row.isRetrying, !row.state.isProblem, row.state != .back {
                Button("Try Again") {}.disabled(true)
            } else if row.state.isProblem, actions.canRetry(row.tab) {
                Button("Try Again") { actions.retry(row.tab) }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        switch screen {
        case .confirming(_, _, let probing):
            Button("Cancel", action: actions.dismissConfirmation).keyboardShortcut(.cancelAction)
            Button("Restart Server", action: actions.confirm)
                .keyboardShortcut(.defaultAction)
                .disabled(probing)
        case .requesting:
            closeButton
        case .report(let report, _, _, let actionInFlight):
            switch report.stage {
            case .waiting:
                Button("Close", action: actions.close).disabled(closeDisabled)
                Button("Cancel", action: actions.cancelWait)
                    .keyboardShortcut(.cancelAction)
                    .disabled(actionInFlight)
                Button("Restart Now", action: actions.restartNow).disabled(actionInFlight)
            case .restarting:
                closeButton
            case .resuming:
                if report.isFinished {
                    Button("Done", action: actions.done).keyboardShortcut(.defaultAction)
                } else {
                    closeButton
                }
            case .serverFailed:
                Button("Done", action: actions.done).keyboardShortcut(.cancelAction)
                Button("Try Again", action: actions.retryServer).keyboardShortcut(.defaultAction)
            }
        }
    }

    private var closeButton: some View {
        Button("Close", action: actions.close)
            .keyboardShortcut(.cancelAction)
            .disabled(closeDisabled)
    }
}

/// What is still on an earlier version after an update, with a way to move it. It draws nothing
/// until it has something to say, and sits inside a scrolling window.
struct OlderVersionsView: View {
    let model: OlderVersionsModel
    var show: (RestartTabRef) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let list = model.list, list.isShown {
                content(list)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await model.follow() }
        .alert(model.pendingMove?.question ?? "Move now?", isPresented: confirming, presenting: model.pendingMove) { asked in
            // The alert clears the pending move as it closes, before the task below runs.
            Button("Move") { Task { await model.confirmMove(asked) } }
            Button("Cancel", role: .cancel) { model.cancelMove() }
        } message: { asked in
            Text(asked.warning)
        }
    }

    private var confirming: Binding<Bool> {
        Binding(get: { model.pendingMove != nil }, set: { if !$0 { model.cancelMove() } })
    }

    @ViewBuilder private func content(_ list: OlderVersionList) -> some View {
        Divider()
        if list.isCurrent {
            Label("Everything is on the new version.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
            if let lingering = list.lingering {
                Text(lingering).font(.callout).foregroundStyle(.secondary)
            }
        } else if list.rows.isEmpty, list.unlisted == 0 {
            if let trouble = list.trouble {
                Text(trouble).font(.callout).foregroundStyle(.orange)
            }
            if let doubt = list.doubt {
                Text(doubt).font(.callout).foregroundStyle(.secondary)
            }
        } else {
            HStack(alignment: .firstTextBaseline) {
                // The count says there are more when the window is too short to show them.
                Text("Still on an earlier version (\(list.rows.count + list.unlisted))").font(.headline)
                Spacer()
                if list.canMoveAny {
                    Button("Move All Idle") { model.requestMoveAll() }
                        .disabled(model.isMoving)
                }
            }
            Text(list.explanation)
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let lingering = list.lingering {
                Text(lingering).font(.callout).foregroundStyle(.secondary)
            }
            if let problem = model.problem {
                Text(problem).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
            if let trouble = list.trouble {
                Text(trouble).font(.callout).foregroundStyle(.orange)
            }
            if let doubt = list.doubt {
                Text(doubt).font(.callout).foregroundStyle(.secondary)
            }
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(list.rows) { row($0) }
            }
            if list.unlisted > 0 {
                Text("and \(list.unlisted) more \(list.unlisted == 1 ? "terminal" : "terminals")")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ row: OlderVersionRow) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).lineLimit(1).truncationMode(.middle).help(row.title)
                Text("\(row.detail) · \(row.reason.sentence)")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(row.title), \(row.detail). \(row.reason.sentence)")
            Spacer(minLength: 8)
            if let tab = row.tab {
                Button("Show") { show(tab) }
            }
            if row.reason.canMoveNow {
                Button("Move Now") { Task { await model.requestMove(row) } }
                    .disabled(model.isMoving)
            }
        }
    }
}

/// A row's words and symbol, so a status never rests on colour and reads as one sentence.
struct RestartRowText {
    let symbol: String
    let word: String
    let color: Color
    let detail: String
    let sentence: String

    init(_ row: RestartRow) {
        let agent = row.agent?.displayName
        var detail = agent ?? "Tab"
        var spoken: String?
        switch row.state {
        case .working: (symbol, word, color) = ("gearshape.2", "Working", .blue)
        case .awaitingInput: (symbol, word, color) = ("person.crop.circle.badge.questionmark", "Waiting for you", .orange)
        case .stuck:
            (symbol, word, color) = ("exclamationmark.triangle", "May be stuck", .orange)
            if let duration = row.duration { spoken = "No activity for \(Self.duration(duration))" }
        case .connecting: (symbol, word, color) = ("antenna.radiowaves.left.and.right", "Still connecting", .secondary)
        case .waiting: (symbol, word, color) = ("clock", "Waiting", .secondary)
        case .resuming: (symbol, word, color) = ("arrow.clockwise", "Resuming", .blue)
        case .waitingForNetwork: (symbol, word, color) = ("wifi.exclamationmark", "Waiting for the network", .orange)
        case .back:
            (symbol, word, color) = ("checkmark.circle.fill", "Back", .green)
            if !row.losses.isEmpty { spoken = row.losses.map(\.sentence).joined(separator: " ") }
        case .problem(let problem):
            (symbol, word, color) = ("xmark.circle.fill",
                                     problem == .noSavedSession ? "Not resumed" : "Didn’t come back", .red)
            spoken = problem.sentence(agent: row.agent)
        }
        if let spoken {
            detail += " · \(spoken)"
        } else if let duration = row.duration {
            detail += " · \(Self.duration(duration))"
        }
        self.detail = detail
        let described = detail.hasSuffix(".") ? String(detail.dropLast()) : detail
        sentence = "\(row.tab.workspaceName), \(row.tab.tabName), \(described). \(word)."
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let seconds = Int(max(0, seconds))
        if seconds < 60 { return "\(seconds) sec" }
        if seconds < 3_600 { return "\(seconds / 60) min" }
        if seconds < 86_400 { return "\(seconds / 3_600) hr" }
        let days = seconds / 86_400
        return "\(days) \(days == 1 ? "day" : "days")"
    }
}
