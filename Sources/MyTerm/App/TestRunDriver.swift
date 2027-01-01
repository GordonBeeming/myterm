#if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK
import AppKit
import Carbon.HIToolbox
import MyTermCore
import MyTermPlatform
import MyTermRemote
import MyTermUI

/// Lets `script/run_account_dev.sh` drive the development app, which talks to itself and so needs
/// no Accessibility permission.
///
/// It reads one step at a time from `command.json` in the run's folder and answers with
/// `result-<id>.json`. A step marked "event" went through `NSApp.sendEvent`, as a person's would; one
/// marked "action" called what the control calls. A result says what was done, never that it worked.
@MainActor
enum TestRunDriver {
    static let folderVariable = "MYTERM_TEST_RUN_FOLDER"
    static let linkVariable = "MYTERM_TEST_RELAY_LINK"
    private static var task: Task<Void, Never>?
    private static var windowNumber: Int?

    struct Step: Decodable {
        var id: Int
        var `do`: String
        var key: String?
        var mods: [String]?
        var text: String?
        var x: Double?
        var y: Double?
        var width: Double?
        var height: Double?
        var path: [String]?
        var server: String?
        var kind: String?
        var value: String?
        var files: [String]?
        var steer: Bool?
        var index: Int?
        /// The window that keys and clicks go to, for an app with more than one open.
        var window: Int?
    }

    struct StepError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func start(_ model: AppModel, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard task == nil else { return }
        if environment[linkVariable] == "1", !model.companionHost.hasLinkedRelay {
            model.companionHost.signIn(relayAddress: "https://" + TestRelayHook.relayHost, registerWorkerAccount: true)
        }
        guard let folder = environment[folderVariable].map({ URL(fileURLWithPath: $0, isDirectory: true) }) else { return }
        task = Task {
            let command = folder.appendingPathComponent("command.json")
            var last = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let data = try? Data(contentsOf: command),
                      let step = try? JSONDecoder().decode(Step.self, from: data), step.id > last else { continue }
                last = step.id
                windowNumber = step.window
                // SwiftUI controls ignore a click while the app is in the background.
                if windowNumber != nil { NSApp.activate(ignoringOtherApps: true) }
                var result: [String: Any] = ["id": step.id, "do": step.do]
                do {
                    result["via"] = try await run(step, model: model)
                    // Lets the views and the server catch up with what the step started.
                    try await Task.sleep(for: .milliseconds(1_500))
                } catch {
                    result["error"] = error.localizedDescription
                }
                result["state"] = state(model)
                do {
                    let json = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
                    try json.write(to: folder.appendingPathComponent("result-\(step.id).json"), options: .atomic)
                } catch {
                    FileHandle.standardError.write(Data("MyTerm test driver: \(error.localizedDescription)\n".utf8))
                }
            }
        }
    }

    private static func window() throws -> NSWindow {
        if let windowNumber {
            guard let named = NSApp.window(withWindowNumber: windowNumber) else { throw StepError("no such window") }
            return named.attachedSheet ?? named
        }
        let candidates = NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }
        // A sheet takes the events while it is up.
        guard let window = candidates.first(where: { $0.attachedSheet != nil })?.attachedSheet
            ?? NSApp.keyWindow ?? candidates.first else { throw StepError("the app has no window") }
        return window
    }

    private static func run(_ step: Step, model: AppModel) async throws -> String {
        switch step.do {
        case "state":
            return "none"
        case "key":
            try press(step.key ?? "", mods: step.mods ?? [])
            return "event"
        case "type":
            for character in step.text ?? "" {
                try press(character == "\n" ? "return" : String(character), mods: [])
                try await Task.sleep(for: .milliseconds(12))
            }
            return "event"
        case "click":
            try click(x: step.x ?? 0, y: step.y ?? 0, mods: step.mods ?? [])
            return "event"
        case "scroll":
            // `width` and `height` are how far, as a trackpad's points.
            try await scroll(x: step.x ?? 0, y: step.y ?? 0, by: CGSize(width: step.width ?? 0, height: step.height ?? 0))
            return "event"
        case "pick":
            // A pop-up opened by a click would hold the run loop this driver needs to answer.
            let content = try window().contentView
            guard let button = popUpButtons(in: content).first(where: { $0.itemTitles.contains(step.value ?? "") }),
                  let menu = button.menu else { throw StepError("no pop-up offers \(step.value ?? "")") }
            menu.performActionForItem(at: button.indexOfItem(withTitle: step.value ?? ""))
            return "action"
        case "resize":
            try window().setContentSize(NSSize(width: step.width ?? 1_200, height: step.height ?? 800))
            return "action"
        case "menu":
            try menu(step.path ?? [])
            return "action"
        case "newTab", "split", "workspace":
            let target = try target(step.server, model: model)
            switch (step.do, step.kind ?? "terminal") {
            case ("newTab", "terminal"): model.createTerminalTab(on: target)
            case ("newTab", "browser"): model.createBrowserTab(on: target)
            case ("newTab", "conversation"): model.createConversationTab(on: target)
            case ("split", _): model.splitFocusedTerminal(orientation: .horizontal, on: target)
            case ("workspace", _): model.createWorkspace(on: target)
            default: throw StepError("unknown kind")
            }
            return "action"
        case "selectTab":
            let tabs = model.selectedWorkspace.allTabs
            guard let index = step.index, tabs.indices.contains(index),
                  let group = model.selectedWorkspace.orderedGroups.first(where: { $0.tabs.contains { $0.id == tabs[index].id } })
            else { throw StepError("no such tab") }
            model.selectTab(tabs[index].id, in: group.id)
            return "action"
        case "selectWorkspace":
            model.selectWorkspace(at: step.index ?? 0)
            return "action"
        case "imageClipboard":
            guard let file = step.files?.first else { throw StepError("no image file") }
            guard let tabID = model.selectedWorkspace.selectedTabID, let pane = model.remotePanes.panes[tabID] else {
                throw StepError("the tab in front is not another server's terminal")
            }
            let board = NSPasteboard.withUniqueName()
            guard board.setData(try Data(contentsOf: URL(fileURLWithPath: file)), forType: .png) else {
                throw StepError("the image was not put on the private clipboard")
            }
            pane.usePasteboardForTestRun(board)
            return "action"
        case "conversations":
            await model.setUsesConversations(true)
            return "action"
        case "choose":
            guard let kind = step.kind.flatMap(ConversationChip.Kind.init(rawValue:)) else { throw StepError("unknown chip") }
            await (try conversation(model)).choose(kind, step.value ?? "")
            return "action"
        case "send":
            let pane = try conversation(model)
            var text = step.text ?? ""
            let sources: [ConversationImageFiles.Source] = (step.files ?? []).map {
                let url = URL(fileURLWithPath: $0)
                return ["png", "jpg", "jpeg", "gif"].contains(url.pathExtension.lowercased()) ? .file(url) : .document(url)
            }
            if !sources.isEmpty {
                guard let placeholders = pane.attach(sources) else {
                    throw StepError(pane.actionError ?? "the attachments were refused")
                }
                text = placeholders + text
            }
            pane.draft = text
            let deadline = ContinuousClock.now.advanced(by: .seconds(60))
            while !pane.canSend, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(200)) }
            guard pane.canSend else { throw StepError(pane.actionError ?? "the message cannot be sent yet") }
            // Not awaited: a first message is not done until the conversation exists.
            Task { await pane.send(steer: step.steer ?? false) }
            return "action"
        case "approve", "deny":
            let pane = try conversation(model)
            guard let prompt = openPrompts(pane).first else { throw StepError("no open prompt") }
            if prompt.kind == .question {
                guard let option = prompt.options.first(where: { $0.label == step.value || $0.id == step.value })
                    ?? prompt.options.first else { throw StepError("no option") }
                pane.select(option.id, in: prompt)
                await pane.answer(prompt)
            } else {
                await pane.answer(prompt, decision: .permission(step.do == "approve" ? .allow : .deny))
            }
            return "action"
        case "stop":
            await (try conversation(model)).interrupt()
            return "action"
        case "steerQueue":
            await (try conversation(model)).steerQueue()
            return "action"
        case "quit":
            NSApp.terminate(nil)
            return "action"
        default:
            throw StepError("unknown step")
        }
    }

    private static func target(_ name: String?, model: AppModel) throws -> ServerTarget {
        guard let name else { return .focused }
        if name == "This Mac" { return .server(nil) }
        guard let option = model.serverChoice.options.first(where: { $0.name == name }) else {
            throw StepError("no server named \(name)")
        }
        return .server(option.serverID)
    }

    private static func conversation(_ model: AppModel) throws -> ConversationViewModel {
        let workspace = model.selectedWorkspace
        guard let pane = workspace.selectedTab?.conversationSession else { throw StepError("the tab in front is not a conversation") }
        return model.conversationViewModel(for: pane, workspaceID: workspace.id)
    }

    private static func openPrompts(_ pane: ConversationViewModel) -> [ConversationPrompt] {
        pane.entries.compactMap {
            if case .prompt(let entry) = $0, entry.isOpen { entry.request } else { nil }
        }
    }

    private static func popUpButtons(in view: NSView?) -> [NSPopUpButton] {
        guard let view else { return [] }
        return ((view as? NSPopUpButton).map { [$0] } ?? []) + view.subviews.flatMap { popUpButtons(in: $0) }
    }

    // MARK: Events

    private static let namedKeys: [String: (Int, String)] = [
        "return": (kVK_Return, "\r"), "escape": (kVK_Escape, "\u{1b}"), "tab": (kVK_Tab, "\t"),
        "delete": (kVK_Delete, "\u{7f}"), "space": (kVK_Space, " "),
        "up": (kVK_UpArrow, "\u{F700}"), "down": (kVK_DownArrow, "\u{F701}"),
        "left": (kVK_LeftArrow, "\u{F702}"), "right": (kVK_RightArrow, "\u{F703}"),
    ]

    private static let letterCodes: [Character: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
    ]

    private static func flags(_ mods: [String]) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if mods.contains("cmd") { flags.insert(.command) }
        if mods.contains("shift") { flags.insert(.shift) }
        if mods.contains("opt") { flags.insert(.option) }
        if mods.contains("ctrl") { flags.insert(.control) }
        return flags
    }

    private static func press(_ key: String, mods: [String]) throws {
        let window = try window()
        window.makeKey()
        let named = namedKeys[key]
        let code = named?.0 ?? key.lowercased().first.flatMap { letterCodes[$0] } ?? 0
        var characters = named?.1 ?? key
        if mods.contains("shift") { characters = characters.uppercased() }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags(mods), timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: UInt16(code))
            else { throw StepError("the key could not be made") }
            NSApp.sendEvent(event)
        }
    }

    /// `x` and `y` are points from the window's top left, as a capture of the window shows them.
    private static func click(x: Double, y: Double, mods: [String]) throws {
        let window = try window()
        window.makeKey()
        let point = NSPoint(x: x, y: window.frame.height - y)
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: flags(mods), timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            else { throw StepError("the click could not be made") }
            return event
        }
        // Queued first: a view that tracks the mouse waits for the release inside the press.
        NSApp.postEvent(try event(.leftMouseUp), atStart: false)
        NSApp.sendEvent(try event(.leftMouseDown))
    }

    /// Posting it through the system would need a permission, so it is addressed to the window here.
    private static func scroll(x: Double, y: Double, by distance: CGSize) async throws {
        typealias SetLocation = @convention(c) (CGEvent, CGPoint) -> Void
        let window = try window()
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let windowField = CGEventField(rawValue: 51),
              let setLocation = dlsym(defaultHandle, "CGEventSetWindowLocation") else {
            throw StepError("a scroll cannot be addressed to a window on this system")
        }
        let steps = 8
        for _ in 0..<steps {
            guard let event = CGEvent(
                scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                wheel1: Int32(distance.height) / Int32(steps), wheel2: Int32(distance.width) / Int32(steps), wheel3: 0)
            else { throw StepError("the scroll could not be made") }
            // In nanoseconds since the computer started, as the system stamps its own.
            event.timestamp = CGEventTimestamp(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
            event.setIntegerValueField(windowField, value: Int64(window.windowNumber))
            unsafeBitCast(setLocation, to: SetLocation.self)(event, CGPoint(x: x, y: y))
            guard let scroll = NSEvent(cgEvent: event) else { throw StepError("the scroll could not be made") }
            NSApp.postEvent(scroll, atStart: false)
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    private static func menu(_ path: [String]) throws {
        guard var menu = NSApp.mainMenu, !path.isEmpty else { throw StepError("no menu") }
        for (position, title) in path.enumerated() {
            menu.delegate?.menuNeedsUpdate?(menu)
            menu.update()
            guard let index = menu.items.firstIndex(where: { $0.title == title }) else {
                throw StepError("no menu item \(title); there are: \(menu.items.map(\.title).joined(separator: ", "))")
            }
            if position == path.count - 1 {
                guard menu.items[index].isEnabled else { throw StepError("\(title) is disabled") }
                menu.performActionForItem(at: index)
            } else if let submenu = menu.items[index].submenu {
                menu = submenu
            } else {
                throw StepError("\(title) has no submenu")
            }
        }
    }

    // MARK: State

    private static func state(_ model: AppModel) -> [String: Any] {
        let servers = model.remotePanes.servers
        func name(_ id: String?) -> String { id.flatMap { id in servers.first { $0.id == id }?.name ?? id } ?? "This Mac" }
        let workspaces: [[String: Any]] = model.store.workspaces.map { workspace in
            [
                "title": workspace.title,
                "selected": workspace.id == model.store.selectedWorkspaceID,
                "tabs": workspace.allTabs.enumerated().map { index, tab in
                    var value: [String: Any] = [
                        "index": index, "server": name(tab.serverID), "session": tab.serverSessionID ?? "",
                        "front": tab.id == workspace.selectedTabID,
                    ]
                    if let terminal = tab.terminalSession {
                        value["kind"] = "terminal"
                        value["directory"] = terminal.workingDirectory?.path ?? ""
                    } else if let browser = tab.browserSession {
                        value["kind"] = "browser"
                        value["url"] = browser.url.absoluteString
                    } else if let conversation = tab.conversationSession {
                        value["kind"] = "conversation"
                        value["conversation"] = conversation.conversationID ?? ""
                        value["folder"] = conversation.folder
                    }
                    return value
                },
            ]
        }
        let windows: [[String: Any]] = NSApp.windows.filter(\.isVisible).map { window in
            ["number": window.windowNumber, "title": window.title, "width": window.frame.width,
             "height": window.frame.height, "key": window.isKeyWindow]
        }
        var state: [String: Any] = [:]
        state["servers"] = servers.map { ["name": $0.name] }
        state["workspaces"] = workspaces
        state["error"] = model.errorDescription ?? ""
        state["linked"] = model.companionHost.hasLinkedRelay
        state["companion"] = String(describing: model.companionHost.status)
        state["enrollment"] = String(describing: model.serverAccount?.enrollment)
        state["windows"] = windows
        if let pane = try? conversation(model) {
            let chips: [String] = pane.chips.map { chip in
                let offered = chip.choices.map(\.id).joined(separator: ",")
                return "\(chip.kind.rawValue)=\(chip.value) [\(offered)]"
            }
            let attachments: [String] = pane.draftImages.map { String(String(describing: $0).prefix(300)) }
            let prompts: [String] = openPrompts(pane).map { "\($0.title) \($0.command ?? "")" }
            let entries: [String] = pane.entries.suffix(12).map { String(String(describing: $0).prefix(600)) }
            var conversation: [String: Any] = [:]
            conversation["id"] = pane.conversationID ?? ""
            conversation["server"] = pane.serverName
            conversation["state"] = String(describing: pane.state)
            conversation["draft"] = pane.draft
            conversation["error"] = pane.actionError ?? ""
            conversation["optionsError"] = pane.optionsError ?? ""
            conversation["chips"] = chips
            conversation["attachments"] = attachments
            conversation["queued"] = pane.messageQueue.count
            conversation["prompts"] = prompts
            conversation["entries"] = entries
            state["conversation"] = conversation
        }
        return state
    }
}
#endif
