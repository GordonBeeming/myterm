import AppKit
import MyTermCore
import SwiftTerm
import XCTest
@testable import MyTermPlatform

private final class FocusableTerminalTestView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

final class TerminalSessionConfigurationTests: XCTestCase {
    @MainActor
    func testTerminalBackingColorFollowsConfiguredAppearance() throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        let color = NSColor(srgbRed: 0.19, green: 0.37, blue: 0.51, alpha: 1)
        view.nativeBackgroundColor = color
        let background = try XCTUnwrap(view.layer?.backgroundColor)
        XCTAssertEqual(NSColor(cgColor: background)?.usingColorSpace(.sRGB), color)
    }

    @MainActor
    func testUnsupportedShellWarnsWithoutSendingTheSavedCommand() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "myterm-custom-shell-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "command-ran")
        let session = try SwiftTermTerminalSession(configuration: TerminalSessionConfiguration(
            shell: URL(fileURLWithPath: "/bin/sh"), workingDirectory: root, shellArguments: ["-i"],
            initialCommand: "printf ran > '\(marker.path)'", environment: ["HOME": root.path, "ENV": ""]
        ))
        defer { session.terminate() }
        var warned = false
        var failed = false
        session.onEvent = { event in
            if case .initialCommandFailed = event { warned = true }
            if case .failed = event { failed = true }
        }
        try session.start()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(warned)
        XCTAssertFalse(failed)
        XCTAssertTrue(session.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        try session.sendRemoteInput(Data("printf manual > '\(marker.path)'\r".utf8),
                                    generation: session.remoteCheckpoint().generation)
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "manual")
    }

    @MainActor
    func testBashLoginStartupCannotConsumeTheRestoredCommand() async throws {
        try await verifyStartupInput(shell: URL(fileURLWithPath: "/bin/bash"), fish: false)
    }

    @MainActor
    func testBashPromptChangesMadeDuringFirstRenderSurviveRecovery() async throws {
        try await verifyStartupInput(shell: URL(fileURLWithPath: "/bin/bash"), fish: false, promptRewritesItself: true)
    }

    @MainActor
    func testBashRecoveryWaitsForAllCommandOutputs() async throws {
        try await verifyStartupInput(shell: URL(fileURLWithPath: "/bin/bash"), fish: false,
                                     promptRewritesItself: true, pauseBeforeHistory: true)
    }

    @MainActor
    func testBashPromptCommandsAppendedDuringFirstRenderSurviveRecovery() async throws {
        try await verifyStartupInput(shell: URL(fileURLWithPath: "/bin/bash"), fish: false, promptAppendsCommand: true)
    }

    @MainActor
    func testBashSemicolonPromptAppendKeepsLaterPromptsWorking() async throws {
        try await verifyStartupInput(shell: URL(fileURLWithPath: "/bin/bash"), fish: false, promptAppendsSemicolon: true)
    }

    @MainActor
    func testFishStartupCannotConsumeTheRestoredCommand() async throws {
        guard let path = ProcessInfo.processInfo.environment["MYTERM_TEST_FISH_BINARY"] else {
            throw XCTSkip("Set MYTERM_TEST_FISH_BINARY to run the real fish integration")
        }
        try await verifyStartupInput(shell: URL(fileURLWithPath: path), fish: true)
    }

    @MainActor
    func testFishDefaultPromptCanResumeAfterStartupReadsInput() async throws {
        guard let path = ProcessInfo.processInfo.environment["MYTERM_TEST_FISH_BINARY"] else {
            throw XCTSkip("Set MYTERM_TEST_FISH_BINARY to run the real fish integration")
        }
        try await verifyStartupInput(shell: URL(fileURLWithPath: path), fish: true, fishUsesDefaultPrompt: true)
    }

    @MainActor
    func testFishAutoloadedPromptCanResumeAfterStartupReadsInput() async throws {
        guard let path = ProcessInfo.processInfo.environment["MYTERM_TEST_FISH_BINARY"] else {
            throw XCTSkip("Set MYTERM_TEST_FISH_BINARY to run the real fish integration")
        }
        try await verifyStartupInput(shell: URL(fileURLWithPath: path), fish: true, fishUsesDefaultPrompt: true,
                                    fishAutoloadedPrompt: true)
    }

    @MainActor
    private func verifyStartupInput(shell: URL, fish: Bool, promptRewritesItself: Bool = false,
                                    promptAppendsCommand: Bool = false, promptAppendsSemicolon: Bool = false,
                                    fishUsesDefaultPrompt: Bool = false, fishAutoloadedPrompt: Bool = false,
                                    pauseBeforeHistory: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "myterm-shell-startup-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "command-ran")
        let completion = root.appending(path: "command-completed")
        if fish {
            let config = root.appending(path: "config/fish")
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
            if fishAutoloadedPrompt {
                let functions = config.appending(path: "functions")
                try FileManager.default.createDirectory(at: functions, withIntermediateDirectories: true)
                try "function fish_prompt; printf 'autoloaded> '; end\n".write(
                    to: functions.appending(path: "fish_prompt.fish"), atomically: true, encoding: .utf8)
            }
            let prompt = fishUsesDefaultPrompt ? "" : "function fish_prompt; printf '$ '; end\n"
            try "set fish_greeting\n/bin/bash --noprofile --norc -c 'read -t 1 startup_input'\n\(prompt)".write(
                to: config.appending(path: "config.fish"), atomically: true, encoding: .utf8)
        } else {
            let promptCommand = promptAppendsSemicolon
                ? #"PROMPT_COMMAND="printf user-prompt > prompt-ran; PROMPT_COMMAND+=';:'""#
                : promptAppendsCommand
                ? #"PROMPT_COMMAND="printf user-prompt > prompt-ran; PROMPT_COMMAND+=\$'\n:'""#
                : promptRewritesItself
                ? #"PROMPT_COMMAND="printf user-prompt > prompt-ran; PROMPT_COMMAND='printf user-prompt > prompt-ran'""#
                : "PROMPT_COMMAND='printf user-prompt > prompt-ran'"
            try "HISTFILE='\(root.appending(path: "history").path)'\nhistory -s 'echo previous'\nread -t 1 startup_input\n\(promptCommand)\nPS1='$ '\n".write(
                to: root.appending(path: ".bash_profile"), atomically: true, encoding: .utf8)
        }
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")
        let bashPromptReset = promptAppendsSemicolon ? "" : "PROMPT_COMMAND=''; "
        let historyDelay = pauseBeforeHistory ? "/bin/sleep 0.2; " : ""
        // HOME here is the child shell's actual isolated home, never the runner's environment.
        let session = try SwiftTermTerminalSession(configuration: TerminalSessionConfiguration(
            shell: shell, workingDirectory: root, shellArguments: ["-l", "-i"],
            initialCommand: (fish ? "printf ran > '\(marker.path)'" :
                "printf '%s\\n%s' \"$PS1\" \"$PROMPT_COMMAND\" > '\(marker.path)'; \(historyDelay)\(bashPromptReset)history > '\(root.appending(path: "history-state").path)'")
                + "; printf complete > '\(completion.path)'",
            environment: ["HOME": root.path, "XDG_CONFIG_HOME": root.appending(path: "config").path,
                          "XDG_DATA_HOME": root.appending(path: "data").path, "BASH_ENV": "",
                          "MYTERM_RESOURCE_DIR": resources.path]
        ))
        defer { session.terminate() }
        try session.start()
        for _ in 0..<150 {
            // The prompt snapshot is the first command output, so it can exist while
            // Bash is still writing history. Only the final publication completes the list.
            if FileManager.default.fileExists(atPath: completion.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: completion.path), "\(shell.lastPathComponent) did not finish the restored command list")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "\(shell.lastPathComponent) startup consumed the restored command")
        if fishAutoloadedPrompt {
            XCTAssertTrue(session.contentSnapshot(maximumCharacters: 8_000).contains("autoloaded> "))
        }
        if !fish {
            let restoredPrompt = try String(contentsOf: marker, encoding: .utf8)
            if promptAppendsSemicolon {
                XCTAssertTrue(restoredPrompt.hasSuffix(";:"))
                let second = root.appending(path: "second-command")
                try session.sendRemoteInput(Data("printf second > '\(second.path)'\r".utf8),
                                            generation: session.remoteCheckpoint().generation)
                for _ in 0..<100 {
                    if FileManager.default.fileExists(atPath: second.path) { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertEqual(try String(contentsOf: second, encoding: .utf8), "second")
                XCTAssertFalse(session.contentSnapshot(maximumCharacters: 8_000).contains("command not found"))
            } else if promptAppendsCommand {
                XCTAssertFalse(restoredPrompt.contains("_myterm_prepare_prompt"))
                XCTAssertTrue(restoredPrompt.hasSuffix("\n:"))
            } else {
                XCTAssertEqual(restoredPrompt, "$ \nprintf user-prompt > prompt-ran")
            }
            XCTAssertEqual(try String(contentsOf: root.appending(path: "prompt-ran"), encoding: .utf8), "user-prompt")
            XCTAssertFalse(try String(contentsOf: root.appending(path: "history-state"), encoding: .utf8)
                .contains("_myterm_finish_startup"))
            XCTAssertTrue(try String(contentsOf: root.appending(path: "history-state"), encoding: .utf8)
                .contains("echo previous"))
        }
    }

    @MainActor
    func testInitialCommandSurvivesStartupReadingTerminalInput() async throws {
        try await verifyZshStartupInput(promptReadsInput: false)
    }

    @MainActor
    func testInitialCommandSurvivesZshPromptReadingTerminalInput() async throws {
        try await verifyZshStartupInput(promptReadsInput: true)
    }

    @MainActor
    func testInitialCommandWaitsForZshRightPromptAndEditorQueries() async throws {
        try await verifyZshStartupInput(promptReadsInput: true, rightPromptAndEditorRead: true)
    }

    @MainActor
    private func verifyZshStartupInput(promptReadsInput: Bool, rightPromptAndEditorRead: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "myterm-startup-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "command-ran")
        // Prompt tooling can consume queued terminal input while querying the terminal.
        let startup = promptReadsInput
            ? "setopt PROMPT_SUBST\nstartup_prompt() { read -t 0.5 prompt_input; print -nr '$ '; }\nPS1='$(startup_prompt)'\n"
            : "read -t 0.5 startup_input\nPS1='$ '\n"
        let editorStartup = rightPromptAndEditorRead ? """
        right_prompt() { read -t 0.5 right_input; print -nr right; }
        RPROMPT='$(right_prompt)'
        late_prompt() { PS1='$(startup_prompt)'; }
        precmd() { precmd_functions+=(late_prompt); zle -N zle-line-init user_editor_init; }
        user_editor_init() { read -t 0.5 editor_input; return 0; }
        zle -N zle-line-init user_editor_init
        """ : ""
        try "HISTFILE=/dev/null\n\(startup)\(editorStartup)\n".write(
            to: root.appending(path: ".zshrc"), atomically: true, encoding: .utf8
        )
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")
        let session = try SwiftTermTerminalSession(configuration: TerminalSessionConfiguration(
            shell: URL(fileURLWithPath: "/bin/zsh"), workingDirectory: root,
            shellArguments: ["-l", "-i"], initialCommand: "printf ran > '\(marker.path)'",
            environment: ["ZDOTDIR": resources.appending(path: "zsh").path,
                          "MYTERM_ORIGINAL_ZDOTDIR": root.path, "MYTERM_RESOURCE_DIR": resources.path]
        ))
        defer { session.terminate() }
        try session.start()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: marker.path) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path),
                      "The resume command must run after shell startup, rather than becoming startup input")
    }

    @MainActor
    func testMissingStartupReadinessWarnsWithoutEndingTheShell() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "myterm-no-readiness-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "export HISTFILE=/dev/null\nexec /bin/zsh -f\n".write(
            to: root.appending(path: ".zshrc"), atomically: true, encoding: .utf8
        )
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")
        let marker = root.appending(path: "command-ran")
        let session = try SwiftTermTerminalSession(configuration: TerminalSessionConfiguration(
            shell: URL(fileURLWithPath: "/bin/zsh"), workingDirectory: root,
            shellArguments: ["-i"], initialCommand: "printf ran > '\(marker.path)'",
            environment: ["ZDOTDIR": resources.appending(path: "zsh").path,
                          "MYTERM_ORIGINAL_ZDOTDIR": root.path, "MYTERM_RESOURCE_DIR": resources.path]
        ))
        defer { session.terminate() }
        session.startupReadinessGracePeriod = 0.3
        var notice: String?
        var failed = false
        session.onEvent = { event in
            if case .runtimeNotice(let message) = event { notice = message }
            if case .initialCommandFailed = event { failed = true }
            if case .failed = event { failed = true }
        }
        try session.start()
        let deadline = Date().addingTimeInterval(5)
        while notice == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(notice?.contains("printf ran") == true, "The waiting notice must name the command to run manually")
        XCTAssertFalse(failed)
        XCTAssertTrue(session.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    @MainActor
    func testSlowShellStillRunsTheSavedCommandAfterTheGracePeriod() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "myterm-slow-readiness-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A cold login with many shells starting at once can hold the first prompt back this way.
        try "HISTFILE=/dev/null\n/bin/sleep 1\n".write(
            to: root.appending(path: ".zshrc"), atomically: true, encoding: .utf8
        )
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")
        let marker = root.appending(path: "command-ran")
        let session = try SwiftTermTerminalSession(configuration: TerminalSessionConfiguration(
            shell: URL(fileURLWithPath: "/bin/zsh"), workingDirectory: root,
            shellArguments: ["-i"], initialCommand: "printf ran > '\(marker.path)'",
            environment: ["ZDOTDIR": resources.appending(path: "zsh").path,
                          "MYTERM_ORIGINAL_ZDOTDIR": root.path, "MYTERM_RESOURCE_DIR": resources.path]
        ))
        defer { session.terminate() }
        session.startupReadinessGracePeriod = 0.2
        var events: [TerminalSessionEvent] = []
        session.onEvent = { events.append($0) }
        try session.start()
        let deadline = Date().addingTimeInterval(8)
        while !FileManager.default.fileExists(atPath: marker.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "A slow shell must still receive its saved command")
        let noticeIndex = events.firstIndex { if case .runtimeNotice = $0 { true } else { false } }
        let sentIndex = events.firstIndex(of: .initialCommandSentAfterDelay)
        XCTAssertNotNil(noticeIndex)
        XCTAssertNotNil(sentIndex)
        if let noticeIndex, let sentIndex { XCTAssertLessThan(noticeIndex, sentIndex) }
        XCTAssertFalse(events.contains { if case .initialCommandFailed = $0 { true } else { false } })
    }

    // Channel values are full-scale so the expected NSColor can be written out directly
    // instead of re-deriving MyTermPlatform's 16-bit-to-unit-interval conversion here.
    private static let themedRuntimeConfiguration = TerminalRuntimeConfiguration(
        appearance: TerminalAppearance(
            foreground: TerminalColor(red: .max, green: 0, blue: 0),
            background: TerminalColor(red: 0, green: 0, blue: .max)
        )
    )
    private static let themeForegroundColor = NSColor(red: 1, green: 0, blue: 0, alpha: 1)
    private static let themeBackgroundColor = NSColor(red: 0, green: 0, blue: 1, alpha: 1)

    @MainActor
    func testForegroundProcessDetectionIgnoresIdleShellAndFindsActiveJob() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "myterm-foreground-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "HISTFILE=/dev/null\n".write(to: root.appending(path: ".zshrc"), atomically: true, encoding: .utf8)
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")
        let session = try SwiftTermTerminalSession(
            configuration: TerminalSessionConfiguration(
                shell: URL(fileURLWithPath: "/bin/zsh"), workingDirectory: root,
                initialCommand: "/bin/sleep 30",
                environment: ["ZDOTDIR": resources.appending(path: "zsh").path,
                              "MYTERM_ORIGINAL_ZDOTDIR": root.path, "HISTFILE": "/dev/null"]
            )
        )
        defer { session.terminate() }

        try session.start()
        var activeProcessName: String?
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            activeProcessName = session.activeForegroundProcessName
            if activeProcessName == "sleep" { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        XCTAssertEqual(activeProcessName, "sleep")
    }

    func testRuntimeConfigurationClampsInvalidFontAndScrollbackValues() {
        let configuration = TerminalRuntimeConfiguration(fontSize: 0, scrollbackLines: -1)

        XCTAssertEqual(configuration.fontSize, 1)
        XCTAssertEqual(configuration.scrollbackLines, 0)
    }

    func testConfigurationCarriesRuntimeAndRestoredOutputSettings() {
        let runtime = TerminalRuntimeConfiguration(
            fontName: "An Installed Font Is Not Required",
            fontSize: 15,
            appearance: TerminalAppearance(
                foreground: TerminalColor(red: 1, green: 2, blue: 3),
                background: TerminalColor(red: 4, green: 5, blue: 6),
                cursor: TerminalCursorConfiguration(shape: .bar, blinks: false)
            ),
            scrollbackLines: 800,
            optionAsMeta: false,
            emacsWordSelectionEnabled: false
        )
        let configuration = TerminalSessionConfiguration(
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            runtimeConfiguration: runtime,
            restoredOutput: "previous output"
        )

        XCTAssertEqual(configuration.runtimeConfiguration, runtime)
        XCTAssertFalse(configuration.runtimeConfiguration.emacsWordSelectionEnabled)
        XCTAssertEqual(configuration.restoredOutput, "previous output")
    }

    @MainActor
    func testRuntimeConfigurationAppliesFontAppearanceCursorScrollbackAndOptionMeta() {
        let view = MyTermLocalProcessTerminalView(frame: .zero)
        view.apply(
            runtimeConfiguration: TerminalRuntimeConfiguration(
                fontName: "Missing Test Font",
                fontSize: 17,
                appearance: TerminalAppearance(
                    foreground: TerminalColor(red: 1, green: 2, blue: 3),
                    background: TerminalColor(red: 4, green: 5, blue: 6),
                    cursor: TerminalCursorConfiguration(shape: .bar, blinks: false)
                ),
                scrollbackLines: 42,
                optionAsMeta: false
            )
        )

        XCTAssertEqual(view.font.pointSize, 17)
        XCTAssertFalse(view.optionAsMetaKey)
        XCTAssertEqual(view.getTerminal().options.scrollback, 42)
        XCTAssertEqual(view.getTerminal().foregroundColor.red, 1)
        XCTAssertEqual(view.getTerminal().backgroundColor.blue, 6)
        switch view.getTerminal().options.cursorStyle {
        case .steadyBar:
            break
        default:
            XCTFail("Expected the configured steady bar cursor.")
        }

        view.apply(runtimeConfiguration: TerminalRuntimeConfiguration())
        XCTAssertEqual(view.nativeForegroundColor, .textColor)
        XCTAssertEqual(view.nativeBackgroundColor, .textBackgroundColor)
    }

    @MainActor
    func testProgramStatusIsIgnoredWhileTheSettingIsOff() {
        let key = ProgramStatusReport.settingKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let view = MyTermLocalProcessTerminalView(frame: .zero)
        var sent: [Data] = []
        var reports: [ProgramStatusReport] = []
        var explicitProbes = 0
        view.onPersistentInput = { sent.append($0) }
        view.onProgramStatus = { reports.append($0) }
        view.onProgramStatusProbe = { explicitProbes += 1 }
        let probe = "\u{1B}]7501;?\u{1B}\\"
        let report = "\u{1B}]7501;state=working:app=claude-code\u{1B}\\"

        UserDefaults.standard.set(false, forKey: key)
        view.feed(text: probe + report)
        XCTAssertTrue(sent.isEmpty, "no probe answer with the setting off")
        XCTAssertTrue(reports.isEmpty, "an unsolicited report is not read with the setting off")

        UserDefaults.standard.set(true, forKey: key)
        view.feed(text: probe + report)
        XCTAssertEqual(sent, [Data(ProgramStatusReport.probeReply.utf8)])
        XCTAssertEqual(reports.map(\.state), [.working])
        XCTAssertEqual(explicitProbes, 0)

        // A checkpoint-backed view sends no automatic replies, so the session answers instead.
        view.sendsTerminalResponses = false
        view.feed(text: probe)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(explicitProbes, 1)
    }

    @MainActor
    func testPersistedOutputIsRenderedBeforeProcessStartWithoutTerminalInput() {
        let view = MyTermLocalProcessTerminalView(frame: .zero)

        view.presentPersistedOutput("first\u{1B}[31m\nsecond", maximumCharacters: 20)

        XCTAssertTrue(view.renderedText(maximumCharacters: 200).contains("first\nsecond"))
    }

    @MainActor
    func testSelectedTerminalTextSurvivesLinefeedWithMouseReportingEnabled() {
        let view = MyTermLocalProcessTerminalView(frame: .zero)
        view.allowMouseReporting = true
        view.feed(text: "selected text")
        view.selectAll()

        view.dataReceived(slice: ArraySlice("\nnew output".utf8))

        XCTAssertTrue(view.allowMouseReporting)
        XCTAssertTrue(view.selectionActive)
        XCTAssertTrue(view.getSelection()?.contains("selected text") == true)
        XCTAssertTrue(view.renderedText(maximumCharacters: 200).contains("new output"))

        view.selectNone()
        XCTAssertFalse(view.selectionActive)
    }

    @MainActor
    func testSelectedTerminalTextPreservesDisabledMouseReporting() {
        let view = MyTermLocalProcessTerminalView(frame: .zero)
        view.allowMouseReporting = false
        view.feed(text: "selected text")
        view.selectAll()

        view.dataReceived(slice: ArraySlice("\nnew output".utf8))

        XCTAssertFalse(view.allowMouseReporting)
        XCTAssertTrue(view.selectionActive)
        XCTAssertTrue(view.getSelection()?.contains("selected text") == true)
        XCTAssertTrue(view.renderedText(maximumCharacters: 200).contains("new output"))
    }

    @MainActor
    func testRevealMatchSelectsTheOccurrenceCountedFromTheEnd() {
        let view = MyTermLocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 200))
        // Differing case marks each match: the search ignores case and the selection keeps the buffer's text.
        view.feed(text: "alpha\r\nbeta\r\nAlpha aLPHA\r\ngamma\r\nALPHA\r\n")

        for (occurrence, expected) in [(0, "ALPHA"), (1, "aLPHA"), (2, "Alpha"), (3, "alpha")] {
            view.revealMatch("alpha", occurrenceFromEnd: occurrence)
            XCTAssertEqual(view.getSelection(), expected, "occurrence \(occurrence) from the end")
        }
    }

    @MainActor
    func testRevealMatchLeavesTheSelectionAloneWhenThereIsNoSuchMatch() {
        let view = MyTermLocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 200))
        view.feed(text: "alpha\r\n")

        view.revealMatch("alpha", occurrenceFromEnd: 5)
        XCTAssertFalse(view.selectionActive)
        view.revealMatch("", occurrenceFromEnd: 0)
        XCTAssertFalse(view.selectionActive)
        view.revealMatch("alpha", occurrenceFromEnd: -1)
        XCTAssertFalse(view.selectionActive)
    }

    @MainActor
    func testRevealMatchDoesNothingWhileTheAlternateScreenIsShowing() {
        let view = MyTermLocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 200))
        view.feed(text: "alpha on the normal screen\r\n")
        view.feed(text: "\u{1B}[?1049h")
        view.feed(text: "alpha on the alternate screen\r\n")
        XCTAssertTrue(view.getTerminal().isCurrentBufferAlternate, "the fixture must be on the alternate screen")

        view.revealMatch("alpha", occurrenceFromEnd: 0)
        XCTAssertFalse(view.selectionActive)

        view.feed(text: "\u{1B}[?1049l")
        view.revealMatch("alpha", occurrenceFromEnd: 0)
        XCTAssertTrue(view.selectionActive, "back on the normal screen the reveal works again")
    }

    @MainActor
    func testSearchableTextJoinsSoftWrappedRowsSoCountsMatchTheFind() {
        let view = MyTermLocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 200))
        view.getTerminal().resize(cols: 8, rows: 10)
        view.feed(text: "hit old\r\n123456hit\r\n")

        XCTAssertEqual(view.renderedText(maximumCharacters: 200).trimmingCharacters(in: .newlines), "hit old\n123456hi\nt",
                       "the plain snapshot has a newline at every row")
        let searchable = view.searchableText(maximumCharacters: 200)
        XCTAssertEqual(searchable.trimmingCharacters(in: .newlines), "hit old\n123456hit")

        // The find sees one `hit` after the line `hit old`; counting in the row-split text saw none.
        let identity = JumpPaletteLineIdentity(duplicatesAfter: 0, identicalLines: 1)
        XCTAssertEqual(JumpPalette.occurrenceFromEnd(ofLineTitled: "hit old", identity: identity,
                                                     firstWord: "hit", in: searchable), 1)
        XCTAssertEqual(JumpPalette.occurrenceFromEnd(ofLineTitled: "hit old", identity: identity,
                                                     firstWord: "hit", in: view.renderedText(maximumCharacters: 200)), 0)

        view.revealMatch("hit", occurrenceFromEnd: 1)
        XCTAssertEqual(view.getSelection(), "hit")
    }

    @MainActor
    func testAWordSplitAcrossAWrapIsOneLineAndIsFound() {
        let view = MyTermLocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 200))
        view.getTerminal().resize(cols: 8, rows: 10)
        view.feed(text: "123456ca")
        view.feed(text: "t tail\r\n")

        XCTAssertEqual(view.searchableText(maximumCharacters: 200).trimmingCharacters(in: .newlines), "123456cat tail")
        view.revealMatch("cat", occurrenceFromEnd: 0)
        XCTAssertEqual(view.getSelection(), "cat")
    }

    @MainActor
    func testAFailedRevealKeepsAnExistingSelection() {
        let view = MyTermLocalProcessTerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 200))
        view.feed(text: "alpha\r\nbeta\r\n")
        view.revealMatch("beta", occurrenceFromEnd: 0)
        XCTAssertEqual(view.getSelection(), "beta")

        view.revealMatch("alpha", occurrenceFromEnd: 5)
        view.revealMatch("missing", occurrenceFromEnd: 0)

        XCTAssertTrue(view.selectionActive)
        XCTAssertEqual(view.getSelection(), "beta")
    }

    @MainActor
    func testRenderedTextReturnsOnlyTheRequestedTail() {
        let view = MyTermLocalProcessTerminalView(frame: .zero)
        view.feed(text: (1...100).map { "line \($0)" }.joined(separator: "\r\n"))

        let snapshot = view.renderedText(maximumCharacters: 24)

        XCTAssertLessThanOrEqual(snapshot.count, 24)
        XCTAssertTrue(snapshot.hasSuffix("line 99\nline 100\n"))
    }

    func testInputTranslatorMapsMyTermShortcutsInNonKittyMode() {
        let cases: [(TerminalInputEvent, [UInt8])] = [
            (.init(keyCode: 36, charactersIgnoringModifiers: "\r", modifiers: [.shift]), [0x0A]),
            (.init(keyCode: 76, charactersIgnoringModifiers: "\r", modifiers: [.shift, .numericPad]), [0x0A]),
            (.init(keyCode: 51, charactersIgnoringModifiers: "\u{7F}", modifiers: [.command]), [0x15]),
            (.init(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.command]), [0x01]),
            (.init(keyCode: 124, charactersIgnoringModifiers: "", modifiers: [.command]), [0x05]),
            (.init(keyCode: 126, charactersIgnoringModifiers: "", modifiers: [.command]), Array("\u{1B}[1;9A".utf8)),
            (.init(keyCode: 125, charactersIgnoringModifiers: "", modifiers: [.command, .capsLock]), Array("\u{1B}[1;9B".utf8)),
        ]

        for (event, expected) in cases {
            XCTAssertEqual(TerminalInputTranslator.sequence(for: event, kittyKeyboardEnabled: false), expected)
        }
    }

    func testInputTranslatorLeavesKittyAndUnownedKeysForSwiftTerm() {
        let commandLeft = TerminalInputEvent(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.command])
        let commandRight = TerminalInputEvent(keyCode: 124, charactersIgnoringModifiers: "", modifiers: [.command])
        let commandDelete = TerminalInputEvent(keyCode: 51, charactersIgnoringModifiers: "", modifiers: [.command])
        let plainReturn = TerminalInputEvent(keyCode: 36, charactersIgnoringModifiers: "\r", modifiers: [])
        let plainArrow = TerminalInputEvent(keyCode: 126, charactersIgnoringModifiers: "", modifiers: [])
        let unrelatedShortcut = TerminalInputEvent(keyCode: 8, charactersIgnoringModifiers: "c", modifiers: [.command])

        for kittyKeyboardEnabled in [false, true] {
            XCTAssertEqual(
                TerminalInputTranslator.sequence(for: commandLeft, kittyKeyboardEnabled: kittyKeyboardEnabled),
                [0x01]
            )
            XCTAssertEqual(
                TerminalInputTranslator.sequence(for: commandRight, kittyKeyboardEnabled: kittyKeyboardEnabled),
                [0x05]
            )
            XCTAssertEqual(
                TerminalInputTranslator.sequence(for: commandDelete, kittyKeyboardEnabled: kittyKeyboardEnabled),
                [0x15]
            )
        }
        XCTAssertNil(TerminalInputTranslator.sequence(for: plainReturn, kittyKeyboardEnabled: false))
        XCTAssertNil(TerminalInputTranslator.sequence(for: plainArrow, kittyKeyboardEnabled: false))
        XCTAssertNil(TerminalInputTranslator.sequence(for: unrelatedShortcut, kittyKeyboardEnabled: false))
    }

    func testWordSelectionStartsAMarkedShellRegionAndExtendsIt() {
        var selection = TerminalWordSelectionInputState()
        let selectLeft = TerminalInputEvent(
            keyCode: 123,
            charactersIgnoringModifiers: "",
            modifiers: [.shift, .option]
        )

        XCTAssertEqual(selection.sequence(for: selectLeft, kittyKeyboardEnabled: false), [0x00, 0x1B, 0x62])
        XCTAssertEqual(selection.sequence(for: selectLeft, kittyKeyboardEnabled: false), [0x1B, 0x62])
        XCTAssertEqual(selection.netCharacterMovement, -2)
    }

    func testWordSelectionTracksNetMovementWhenDirectionReverses() {
        var selection = TerminalWordSelectionInputState()
        let selectLeft = TerminalInputEvent(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let selectRight = TerminalInputEvent(keyCode: 124, charactersIgnoringModifiers: "", modifiers: [.shift, .option])

        XCTAssertEqual(selection.sequence(for: selectLeft, kittyKeyboardEnabled: false), [0x00, 0x1B, 0x62])
        XCTAssertEqual(selection.sequence(for: selectLeft, kittyKeyboardEnabled: false), [0x1B, 0x62])
        XCTAssertEqual(selection.sequence(for: selectRight, kittyKeyboardEnabled: false), [0x1B, 0x66])
        XCTAssertEqual(selection.netCharacterMovement, -1)
        XCTAssertEqual(selection.sequence(for: selectRight, kittyKeyboardEnabled: false), [0x1B, 0x66])
        XCTAssertEqual(selection.netCharacterMovement, 0)
    }

    func testWordSelectionDeletesTheExactMarkedCharactersInEitherDirection() {
        let selectLeft = TerminalInputEvent(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let selectRight = TerminalInputEvent(keyCode: 124, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let backspace = TerminalInputEvent(keyCode: 51, charactersIgnoringModifiers: "\u{7F}", modifiers: [])
        let forwardDelete = TerminalInputEvent(keyCode: 117, charactersIgnoringModifiers: "", modifiers: [])

        var leftSelection = TerminalWordSelectionInputState()
        _ = leftSelection.sequence(for: selectLeft, kittyKeyboardEnabled: false)
        _ = leftSelection.sequence(for: selectLeft, kittyKeyboardEnabled: false)
        XCTAssertEqual(leftSelection.sequence(for: backspace, kittyKeyboardEnabled: false), [0x04, 0x04])
        XCTAssertEqual(leftSelection.netCharacterMovement, 0)

        var rightSelection = TerminalWordSelectionInputState()
        _ = rightSelection.sequence(for: selectRight, kittyKeyboardEnabled: false)
        _ = rightSelection.sequence(for: selectRight, kittyKeyboardEnabled: false)
        XCTAssertEqual(rightSelection.sequence(for: forwardDelete, kittyKeyboardEnabled: false), [0x7F, 0x7F])
        XCTAssertEqual(rightSelection.netCharacterMovement, 0)
    }

    func testWordSelectionCancelsOnOrdinaryInputAndPassesThroughOutsideShellEditing() {
        let selectLeft = TerminalInputEvent(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let plainInput = TerminalInputEvent(keyCode: 0, charactersIgnoringModifiers: "a", modifiers: [])
        let backspace = TerminalInputEvent(keyCode: 51, charactersIgnoringModifiers: "\u{7F}", modifiers: [])

        var selection = TerminalWordSelectionInputState()
        _ = selection.sequence(for: selectLeft, kittyKeyboardEnabled: false)
        XCTAssertNil(selection.sequence(for: plainInput, kittyKeyboardEnabled: false))
        XCTAssertNil(selection.sequence(for: backspace, kittyKeyboardEnabled: false))

        XCTAssertNil(selection.sequence(for: selectLeft, kittyKeyboardEnabled: true))
        XCTAssertEqual(selection.netCharacterMovement, 0)

        _ = selection.sequence(for: selectLeft, kittyKeyboardEnabled: false)
        XCTAssertNil(
            selection.sequence(
                for: selectLeft,
                kittyKeyboardEnabled: false,
                normalShellEditing: false
            )
        )
        XCTAssertEqual(selection.netCharacterMovement, 0)

        XCTAssertNil(
            selection.sequence(
                for: selectLeft,
                kittyKeyboardEnabled: false,
                emacsLineEditing: false
            )
        )
    }

    func testWordSelectionCountsObservedCharactersAndConsumesBoundaryDeletion() {
        let selectLeft = TerminalInputEvent(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let backspace = TerminalInputEvent(keyCode: 51, charactersIgnoringModifiers: "\u{7F}", modifiers: [])
        let start = TerminalInputCursorPosition(column: 5, row: 2)

        var moved = TerminalWordSelectionInputState()
        XCTAssertEqual(
            moved.sequence(for: selectLeft, kittyKeyboardEnabled: false, cursorPosition: start),
            [0x00, 0x1B, 0x62]
        )
        XCTAssertNil(moved.observeCursorPosition(.init(column: 1, row: 2), characterDistance: { _, _ in 4 }))
        XCTAssertEqual(moved.netCharacterMovement, -4)
        XCTAssertEqual(
            moved.sequence(for: backspace, kittyKeyboardEnabled: false, cursorPosition: .init(column: 1, row: 2)),
            [0x04, 0x04, 0x04, 0x04]
        )

        var boundary = TerminalWordSelectionInputState()
        _ = boundary.sequence(for: selectLeft, kittyKeyboardEnabled: false, cursorPosition: start)
        XCTAssertEqual(
            boundary.sequence(for: backspace, kittyKeyboardEnabled: false, cursorPosition: start),
            []
        )
        XCTAssertEqual(boundary.netCharacterMovement, 0)
    }

    func testWordSelectionDefersRapidDeletionUntilThePendingCursorMoveArrives() {
        let selectLeft = TerminalInputEvent(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let backspace = TerminalInputEvent(keyCode: 51, charactersIgnoringModifiers: "\u{7F}", modifiers: [])
        let start = TerminalInputCursorPosition(column: 5, row: 2)

        var selection = TerminalWordSelectionInputState()
        _ = selection.sequence(for: selectLeft, kittyKeyboardEnabled: false, cursorPosition: start)
        XCTAssertEqual(
            selection.sequence(for: backspace, kittyKeyboardEnabled: false, cursorPosition: start),
            []
        )
        XCTAssertEqual(
            selection.observeCursorPosition(.init(column: 2, row: 2), characterDistance: { _, _ in 3 }),
            [0x04, 0x04, 0x04]
        )
        XCTAssertEqual(selection.netCharacterMovement, 0)
    }

    func testWordSelectionIgnoresUnrelatedOutputUntilThePendingCursorMoveArrives() {
        let selectLeft = TerminalInputEvent(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let backspace = TerminalInputEvent(keyCode: 51, charactersIgnoringModifiers: "\u{7F}", modifiers: [])
        let start = TerminalInputCursorPosition(column: 5, row: 12)

        var selection = TerminalWordSelectionInputState()
        _ = selection.sequence(for: selectLeft, kittyKeyboardEnabled: false, cursorPosition: start)
        XCTAssertEqual(
            selection.sequence(for: backspace, kittyKeyboardEnabled: false, cursorPosition: start),
            []
        )

        XCTAssertNil(selection.observeCursorPosition(start, characterDistance: { _, _ in 0 }))
        XCTAssertEqual(
            selection.observeCursorPosition(.init(column: 2, row: 12), characterDistance: { _, _ in 3 }),
            [0x04, 0x04, 0x04]
        )
        XCTAssertEqual(selection.netCharacterMovement, 0)
    }

    func testWordSelectionRecoversAfterATimedOutBoundaryMovement() {
        let selectLeft = TerminalInputEvent(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let selectRight = TerminalInputEvent(keyCode: 124, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let backspace = TerminalInputEvent(keyCode: 51, charactersIgnoringModifiers: "\u{7F}", modifiers: [])
        let start = TerminalInputCursorPosition(column: 0, row: 12)

        var selection = TerminalWordSelectionInputState()
        _ = selection.sequence(for: selectLeft, kittyKeyboardEnabled: false, cursorPosition: start)
        XCTAssertNil(selection.resolvePendingMovementAsNoOp(at: start))
        XCTAssertFalse(selection.hasPendingMovement)

        XCTAssertEqual(
            selection.sequence(for: selectRight, kittyKeyboardEnabled: false, cursorPosition: start),
            [0x1B, 0x66]
        )

        var deletion = TerminalWordSelectionInputState()
        _ = deletion.sequence(for: selectLeft, kittyKeyboardEnabled: false, cursorPosition: start)
        XCTAssertEqual(
            deletion.sequence(for: backspace, kittyKeyboardEnabled: false, cursorPosition: start),
            []
        )
        XCTAssertEqual(deletion.resolvePendingMovementAsNoOp(at: start), [])
        XCTAssertFalse(deletion.hasPendingMovement)

        var settledBoundary = TerminalWordSelectionInputState()
        _ = settledBoundary.sequence(for: selectRight, kittyKeyboardEnabled: false, cursorPosition: start)
        XCTAssertNil(settledBoundary.resolvePendingMovementAsNoOp(at: start))
        XCTAssertNil(
            settledBoundary.sequence(for: backspace, kittyKeyboardEnabled: false, cursorPosition: start)
        )
    }

    func testTerminalInputCursorPositionUsesTheLiveBufferBase() {
        XCTAssertEqual(
            TerminalInputCursorPosition.live(column: 7, row: 4, lineCount: 140, viewportRows: 20),
            TerminalInputCursorPosition(column: 7, row: 124)
        )
    }

    func testWordSelectionQueuesRapidDirectionReversalUntilEachCursorMoveArrives() {
        let selectLeft = TerminalInputEvent(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let selectRight = TerminalInputEvent(keyCode: 124, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let backspace = TerminalInputEvent(keyCode: 51, charactersIgnoringModifiers: "\u{7F}", modifiers: [])
        let start = TerminalInputCursorPosition(column: 5, row: 2)
        let left = TerminalInputCursorPosition(column: 2, row: 2)

        var selection = TerminalWordSelectionInputState()
        XCTAssertEqual(
            selection.sequence(for: selectLeft, kittyKeyboardEnabled: false, cursorPosition: start),
            [0x00, 0x1B, 0x62]
        )
        XCTAssertEqual(
            selection.sequence(for: selectRight, kittyKeyboardEnabled: false, cursorPosition: start),
            []
        )
        XCTAssertEqual(
            selection.observeCursorPosition(left, characterDistance: { _, _ in 3 }),
            [0x1B, 0x66]
        )
        XCTAssertNil(selection.observeCursorPosition(start, characterDistance: { _, _ in 3 }))
        XCTAssertEqual(selection.netCharacterMovement, 0)
        XCTAssertNil(
            selection.sequence(for: backspace, kittyKeyboardEnabled: false, cursorPosition: start)
        )
    }

    func testDeferredDeletePassesThroughAfterASelectionCollapses() {
        let selectLeft = TerminalInputEvent(keyCode: 123, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let selectRight = TerminalInputEvent(keyCode: 124, charactersIgnoringModifiers: "", modifiers: [.shift, .option])
        let forwardDelete = TerminalInputEvent(keyCode: 117, charactersIgnoringModifiers: "", modifiers: [])
        let start = TerminalInputCursorPosition(column: 5, row: 2)
        let left = TerminalInputCursorPosition(column: 2, row: 2)

        var selection = TerminalWordSelectionInputState()
        _ = selection.sequence(for: selectLeft, kittyKeyboardEnabled: false, cursorPosition: start)
        _ = selection.observeCursorPosition(left, characterDistance: { _, _ in 3 })
        _ = selection.sequence(for: selectRight, kittyKeyboardEnabled: false, cursorPosition: left)
        XCTAssertEqual(
            selection.sequence(for: forwardDelete, kittyKeyboardEnabled: false, cursorPosition: left),
            []
        )
        XCTAssertEqual(
            selection.observeCursorPosition(start, characterDistance: { _, _ in 3 }),
            Array("\u{1B}[3~".utf8)
        )
        XCTAssertFalse(selection.hasPendingMovement)
    }

    func testTerminalLinkRouterDisambiguatesCustomAbsoluteRoots() {
        let first = "/workspace/project/first.txt"
        let second = "/mnt/data/second.txt"

        XCTAssertEqual(
            TerminalLinkRouter.url(
                from: first + second,
                clickedRowText: "- \(second)",
                pathExists: { $0 == second }
            ),
            URL(fileURLWithPath: second)
        )
    }

    func testTerminalLinkRouterPreservesAPathWrappedAfterAnExistingDirectory() {
        let directory = "/tmp/project"
        let candidate = directory + "/file.txt"

        XCTAssertEqual(
            TerminalLinkRouter.url(
                from: candidate,
                clickedRowText: directory,
                pathExists: { $0 == candidate || $0 == directory }
            ),
            URL(fileURLWithPath: candidate)
        )
    }

    func testTerminalLinkRouterRejectsMissingPathThatStartsWithAnExistingDirectory() {
        let directory = "/tmp/project"
        let candidate = directory + "/missing.txt"

        XCTAssertNil(
            TerminalLinkRouter.url(
                from: candidate,
                clickedRowText: directory,
                pathExists: { $0 == directory }
            )
        )
    }

    func testTerminalLinkRouterPreservesAValidFullPathBeforeDisambiguatingTheClickedRow() {
        let candidate = "/workspace/project/wrapped/tmp/file.txt"
        let clickedPath = "/tmp/file.txt"

        XCTAssertEqual(
            TerminalLinkRouter.url(
                from: candidate,
                clickedRowText: clickedPath,
                pathExists: { $0 == candidate || $0 == clickedPath }
            ),
            URL(fileURLWithPath: candidate)
        )
    }

    func testShellWordSelectionEditingRequiresTheShellForegroundProcessGroup() {
        XCTAssertTrue(
            MyTermLocalProcessTerminalView.isShellWordSelectionEditing(
                isAlternateScreen: false,
                childFileDescriptor: 4,
                shellProcessID: 101,
                foregroundProcessGroup: 101,
                shellProcessGroup: 101
            )
        )
        XCTAssertFalse(
            MyTermLocalProcessTerminalView.isShellWordSelectionEditing(
                isAlternateScreen: false,
                childFileDescriptor: 4,
                shellProcessID: 101,
                foregroundProcessGroup: 202,
                shellProcessGroup: 101
            )
        )
    }

    func testShellWordSelectionEditingRejectsInvalidProcessStateAndAlternateScreens() {
        let validState = (childFileDescriptor: Int32(4), shellProcessID: pid_t(101), foregroundProcessGroup: pid_t(101), shellProcessGroup: pid_t(101))

        XCTAssertFalse(
            MyTermLocalProcessTerminalView.isShellWordSelectionEditing(
                isAlternateScreen: true,
                childFileDescriptor: validState.childFileDescriptor,
                shellProcessID: validState.shellProcessID,
                foregroundProcessGroup: validState.foregroundProcessGroup,
                shellProcessGroup: validState.shellProcessGroup
            )
        )
        XCTAssertFalse(
            MyTermLocalProcessTerminalView.isShellWordSelectionEditing(
                isAlternateScreen: false,
                childFileDescriptor: -1,
                shellProcessID: validState.shellProcessID,
                foregroundProcessGroup: validState.foregroundProcessGroup,
                shellProcessGroup: validState.shellProcessGroup
            )
        )
        XCTAssertFalse(
            MyTermLocalProcessTerminalView.isShellWordSelectionEditing(
                isAlternateScreen: false,
                childFileDescriptor: validState.childFileDescriptor,
                shellProcessID: 0,
                foregroundProcessGroup: validState.foregroundProcessGroup,
                shellProcessGroup: validState.shellProcessGroup
            )
        )
        XCTAssertFalse(
            MyTermLocalProcessTerminalView.isShellWordSelectionEditing(
                isAlternateScreen: false,
                childFileDescriptor: validState.childFileDescriptor,
                shellProcessID: validState.shellProcessID,
                foregroundProcessGroup: -1,
                shellProcessGroup: validState.shellProcessGroup
            )
        )
        XCTAssertFalse(
            MyTermLocalProcessTerminalView.isShellWordSelectionEditing(
                isAlternateScreen: false,
                childFileDescriptor: validState.childFileDescriptor,
                shellProcessID: validState.shellProcessID,
                foregroundProcessGroup: validState.foregroundProcessGroup,
                shellProcessGroup: -1
            )
        )
    }

    func testCommandVOnlyBecomesControlVForImageClipboardContent() {
        let commandV = TerminalInputEvent(keyCode: 9, charactersIgnoringModifiers: "v", modifiers: [.command])

        XCTAssertEqual(
            TerminalInputTranslator.sequence(
                for: commandV,
                kittyKeyboardEnabled: true,
                clipboardContainsImage: true
            ),
            [0x16]
        )
        XCTAssertNil(
            TerminalInputTranslator.sequence(
                for: commandV,
                kittyKeyboardEnabled: false,
                clipboardContainsImage: false
            )
        )
    }

    func testTerminalPasteboardDistinguishesImagesFromText() {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("myterm-image-paste-test"))
        pasteboard.clearContents()
        pasteboard.setString("plain text", forType: .string)
        XCTAssertFalse(TerminalPasteboard.containsImage(in: pasteboard))

        pasteboard.clearContents()
        let image = NSImage(size: NSSize(width: 2, height: 2))
        XCTAssertTrue(pasteboard.writeObjects([image]))
        XCTAssertTrue(TerminalPasteboard.containsImage(in: pasteboard))
    }

    @MainActor
    func testAWindowlessPaneStaysOnCoreGraphicsWhateverTheGPUPreference() {
        let terminal = MyTermLocalProcessTerminalView(frame: .zero)

        terminal.apply(runtimeConfiguration: TerminalRuntimeConfiguration(gpuRendering: true))

        // Metal binds to a window, so the wish is held until the view gets one.
        XCTAssertFalse(terminal.isUsingMetalRenderer)
    }

    @MainActor
    func testInactivePaneHidesAndRestoresItsCaret() {
        let terminal = MyTermLocalProcessTerminalView(frame: .zero)
        terminal.apply(runtimeConfiguration: Self.themedRuntimeConfiguration)
        XCTAssertEqual(terminal.caretColor, Self.themeForegroundColor)

        terminal.setPaneActive(false)
        XCTAssertEqual(terminal.caretColor, .clear)

        terminal.setPaneActive(true)
        XCTAssertEqual(terminal.caretColor, Self.themeForegroundColor)
    }

    @MainActor
    func testCaretTakesTheThemeTextAndBackgroundColors() {
        let terminal = MyTermLocalProcessTerminalView(frame: .zero)
        terminal.apply(runtimeConfiguration: Self.themedRuntimeConfiguration)

        XCTAssertEqual(terminal.caretColor, Self.themeForegroundColor)
        XCTAssertEqual(terminal.caretTextColor, Self.themeBackgroundColor)

        terminal.apply(runtimeConfiguration: TerminalRuntimeConfiguration())
        XCTAssertEqual(terminal.caretColor, .textColor)
        XCTAssertEqual(terminal.caretTextColor, .textBackgroundColor)
    }

    @MainActor
    func testRethemingAnInactivePaneShowsTheNewCaretColorWhenItComesBack() {
        let terminal = MyTermLocalProcessTerminalView(frame: .zero)
        terminal.apply(runtimeConfiguration: TerminalRuntimeConfiguration())
        terminal.setPaneActive(false)

        terminal.apply(runtimeConfiguration: Self.themedRuntimeConfiguration)
        XCTAssertEqual(terminal.caretColor, .clear)

        terminal.setPaneActive(true)
        XCTAssertEqual(terminal.caretColor, Self.themeForegroundColor)
    }

    @MainActor
    func testTerminalAcceptsTheClickThatActivatesTheApp() {
        let terminal = MyTermLocalProcessTerminalView(frame: .zero)

        XCTAssertTrue(terminal.acceptsFirstMouse(for: nil))
    }

    @MainActor
    func testDraggingASelectionDoesNotOpenTheLink() throws {
        let terminal = MyTermLocalProcessTerminalView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 320)
        )
        var openedURL: URL?
        terminal.onOpenWebURL = { openedURL = $0 }
        let mouseDown = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 10, y: 10),
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            )
        )
        let mouseDragged = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDragged,
                location: NSPoint(x: 80, y: 10),
                modifierFlags: [.command],
                timestamp: 0.1,
                windowNumber: 0,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1
            )
        )
        let mouseUp = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: NSPoint(x: 80, y: 10),
                modifierFlags: [.command],
                timestamp: 0.2,
                windowNumber: 0,
                context: nil,
                eventNumber: 3,
                clickCount: 1,
                pressure: 0
            )
        )

        terminal.mouseDown(with: mouseDown)
        terminal.mouseDragged(with: mouseDragged)
        terminal.requestOpenLink(source: terminal, link: "https://example.com", params: [:])
        XCTAssertNil(openedURL)
        terminal.mouseUp(with: mouseUp)

        terminal.mouseDown(with: mouseDown)
        terminal.requestOpenLink(source: terminal, link: "https://example.com", params: [:])
        XCTAssertEqual(openedURL?.absoluteString, "https://example.com")
    }

    @MainActor
    func testDoubleClickSelectionDoesNotOpenTheSelectedLink() throws {
        let terminal = MyTermLocalProcessTerminalView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 320)
        )
        terminal.feed(text: "https://example.com")
        var openedURL: URL?
        terminal.onOpenWebURL = { openedURL = $0 }
        let doubleClick = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 10, y: 310),
                modifierFlags: [.command],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 2,
                pressure: 1
            )
        )
        let deliberateClick = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 10, y: 310),
                modifierFlags: [.command],
                timestamp: 0.1,
                windowNumber: 0,
                context: nil,
                eventNumber: 2,
                clickCount: 1,
                pressure: 1
            )
        )

        terminal.mouseDown(with: doubleClick)
        terminal.requestOpenLink(source: terminal, link: "https://example.com", params: [:])
        XCTAssertNil(openedURL)

        terminal.mouseDown(with: deliberateClick)
        terminal.requestOpenLink(source: terminal, link: "https://example.com", params: [:])
        XCTAssertEqual(openedURL?.absoluteString, "https://example.com")
    }

    @MainActor
    func testOnlyTheRealFirstResponderReportsItsTerminalPaneAsActive() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: window.contentView?.bounds ?? .zero)
        window.contentView = container

        let terminals = (0..<3).map { _ in
            MyTermLocalProcessTerminalView(frame: .zero)
        }

        var focusedIndexes: [Int] = []
        let hosts = terminals.enumerated().map { index, terminal in
            let host = TerminalSessionHostView(
                contentView: terminal,
                onFocused: { focusedIndexes.append(index) }
            )
            host.frame = NSRect(x: CGFloat(index) * 120, y: 0, width: 120, height: 120)
            container.addSubview(host)
            return host
        }

        XCTAssertTrue(window.makeFirstResponder(terminals[2]))
        XCTAssertTrue(window.firstResponder === terminals[2])
        XCTAssertTrue(window.makeFirstResponder(terminals[1]))
        XCTAssertTrue(window.firstResponder === terminals[1])
        XCTAssertTrue(window.makeFirstResponder(terminals[0]))
        XCTAssertTrue(window.firstResponder === terminals[0])
        XCTAssertTrue(window.makeFirstResponder(terminals[2]))
        XCTAssertTrue(window.firstResponder === terminals[2])

        XCTAssertEqual(focusedIndexes, [2, 1, 0, 2])
        XCTAssertEqual(terminals.filter { window.firstResponder === $0 }.count, 1)
        XCTAssertEqual(hosts.count, 3)
    }

    @MainActor
    func testTerminalHostAnswersEditUndoWithTheHostedUndoManager() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let terminal = MyTermLocalProcessTerminalView(frame: .zero)
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        let host = TerminalSessionHostView(contentView: terminal, undoManager: undoManager)
        window.contentView = host
        XCTAssertTrue(window.makeFirstResponder(terminal))
        let undoItem = NSMenuItem(title: "Undo", action: #selector(TerminalSessionHostView.undo(_:)), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: #selector(TerminalSessionHostView.redo(_:)), keyEquivalent: "Z")

        // The terminal view has no undo of its own, so the chain reaches the host before the window.
        var responder: NSResponder? = window.firstResponder
        while let current = responder, !current.responds(to: #selector(TerminalSessionHostView.undo(_:))) {
            responder = current.nextResponder
        }
        XCTAssertTrue(responder === host)
        XCTAssertFalse(host.validateMenuItem(undoItem), "nothing to undo yet")

        var reopened = 0
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: host) { _ in reopened += 1 }
        undoManager.setActionName("Close Tab")
        undoManager.endUndoGrouping()

        XCTAssertTrue(host.validateMenuItem(undoItem))
        XCTAssertEqual(undoItem.title, "Undo Close Tab")
        XCTAssertFalse(host.validateMenuItem(redoItem))

        host.undo(nil)

        XCTAssertEqual(reopened, 1)
        XCTAssertFalse(host.validateMenuItem(undoItem))
        XCTAssertFalse(host.validateMenuItem(redoItem), "a reopen leaves nothing for Redo")
        XCTAssertEqual(terminal.undoManager, undoManager, "the hosted terminal reports the same manager")
    }

    @MainActor
    func testTerminalHostReplacesTheDisplayedSessionAndTransfersFocus() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let originalTerminal = FocusableTerminalTestView(frame: .zero)
        let replacementTerminal = FocusableTerminalTestView(frame: .zero)
        var focusedCount = 0
        let host = TerminalSessionHostView(
            contentView: originalTerminal,
            onFocused: { focusedCount += 1 }
        )
        window.contentView = host

        XCTAssertTrue(window.makeFirstResponder(originalTerminal))

        host.update(
            contentView: replacementTerminal,
            onFocused: { focusedCount += 1 }
        )
        host.layoutSubtreeIfNeeded()

        XCTAssertNil(originalTerminal.superview)
        XCTAssertTrue(replacementTerminal.superview === host)
        XCTAssertTrue(window.firstResponder === replacementTerminal)
        XCTAssertEqual(replacementTerminal.frame, host.bounds)
        XCTAssertEqual(focusedCount, 2)
    }

    @MainActor
    func testTerminalHostDoesNotRemoveContentReparentedByAnotherHost() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let movedTerminal = FocusableTerminalTestView(frame: .zero)
        let sourceReplacement = NSView(frame: .zero)
        let destinationTerminal = NSView(frame: .zero)
        let sourceHost = TerminalSessionHostView(contentView: movedTerminal)
        let destinationHost = TerminalSessionHostView(contentView: destinationTerminal)
        let container = NSView(frame: .zero)
        window.contentView = container
        container.addSubview(sourceHost)
        container.addSubview(destinationHost)

        destinationHost.update(contentView: movedTerminal, onFocused: nil)
        XCTAssertTrue(window.makeFirstResponder(movedTerminal))
        sourceHost.update(contentView: sourceReplacement, onFocused: nil)

        XCTAssertTrue(movedTerminal.superview === destinationHost)
        XCTAssertTrue(sourceReplacement.superview === sourceHost)
        XCTAssertTrue(window.firstResponder === movedTerminal)
    }

    func testRenderedOutputSanitizesControlsAndKeepsABoundedTail() {
        let output = TerminalOutputSnapshot.plainText(
            from: "first\u{1B}[31m\r\nsecond\u{0007}\tthird",
            maximumCharacters: 12
        )

        XCTAssertEqual(output, "second\tthird")
    }

    @MainActor
    func testContentChangeCoalescerEmitsOneNotificationForABurst() async {
        let coalescer = TerminalContentChangeCoalescer(delay: 0.01)
        let notification = expectation(description: "coalesced notification")
        notification.expectedFulfillmentCount = 1
        var count = 0

        coalescer.notify {
            count += 1
            notification.fulfill()
        }
        coalescer.notify {
            count += 1
            notification.fulfill()
        }

        await fulfillment(of: [notification], timeout: 1)
        XCTAssertEqual(count, 1)
    }

    func testConfigurationCarriesOneShotInitialCommand() {
        let configuration = TerminalSessionConfiguration(
            workingDirectory: URL(fileURLWithPath: "/tmp"),
            initialCommand: "echo ready",
            environment: ["BROWSER": "/Applications/myterm.app/Contents/Resources/myterm-browser"]
        )

        XCTAssertEqual(configuration.initialCommand, "echo ready")
        XCTAssertEqual(
            configuration.environment["BROWSER"],
            "/Applications/myterm.app/Contents/Resources/myterm-browser"
        )
    }

    func testStandardizesWorkingDirectory() {
        let configuration = TerminalSessionConfiguration(
            shell: URL(fileURLWithPath: "/bin/zsh"),
            workingDirectory: URL(fileURLWithPath: "/tmp/../tmp")
        )

        XCTAssertEqual(configuration.workingDirectory.path, "/tmp")
    }

    func testNormalizesOSC7FileURL() {
        let workingDirectory = TerminalWorkingDirectoryNormalizer.normalize(
            "file:///Users/gordon%20beeming/Developer/../workspace"
        )

        XCTAssertEqual(workingDirectory?.path, "/Users/gordon beeming/workspace")
    }

    func testNormalizesShellDirectoryPath() {
        let workingDirectory = TerminalWorkingDirectoryNormalizer.normalize("/tmp/../workspace")

        XCTAssertEqual(workingDirectory?.path, "/workspace")
    }

    func testRejectsNonFileOSC7Value() {
        XCTAssertNil(TerminalWorkingDirectoryNormalizer.normalize("https://example.com/workspace"))
    }

    func testTerminalLinkRouterAcceptsWebURLsAndExistingFilesAndDirectories() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folder = directory.appendingPathComponent("artifacts", isDirectory: true)
        let report = directory.appendingPathComponent("report.html")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(atPath: report.path, contents: Data()))
        defer { try? FileManager.default.removeItem(at: directory) }

        XCTAssertEqual(
            TerminalLinkRouter.url(from: "https://example.com/path?query=yes#result")?.absoluteString,
            "https://example.com/path?query=yes#result"
        )
        XCTAssertEqual(TerminalLinkRouter.url(from: "http://localhost:3000")?.host, "localhost")
        XCTAssertEqual(TerminalLinkRouter.url(from: report.absoluteString)?.path, report.path)
        XCTAssertEqual(TerminalLinkRouter.url(from: report.path)?.path, report.path)
        XCTAssertEqual(TerminalLinkRouter.url(from: folder.path)?.path, folder.path)
        let deepFileLink = TerminalLinkRouter.url(
            from: report.absoluteString + "?theme=dark#section"
        )
        XCTAssertEqual(deepFileLink?.path, report.path)
        XCTAssertEqual(deepFileLink?.query, "theme=dark")
        XCTAssertEqual(deepFileLink?.fragment, "section")
        XCTAssertNil(TerminalLinkRouter.url(from: directory.appendingPathComponent("missing.txt").path))
        XCTAssertNil(TerminalLinkRouter.url(from: "file:///definitely/missing/report.html"))
        XCTAssertNil(TerminalLinkRouter.url(from: "ssh://example.com"))
        XCTAssertNil(TerminalLinkRouter.url(from: "https:///missing-host"))
    }

    func testTerminalLinkRouterResolvesRelativePathsAgainstTheLiveWorkingDirectory() {
        let workingDirectory = URL(fileURLWithPath: "/workspace/project")
        let source = "/workspace/project/Sources/MyTerm/Views/MyTermRootView.swift"
        let readme = "/workspace/README.md"
        let existingPaths = Set([source, readme])

        XCTAssertEqual(
            TerminalLinkRouter.url(
                from: "Sources/MyTerm/Views/MyTermRootView.swift",
                clickedRowText: nil,
                workingDirectory: workingDirectory,
                pathExists: existingPaths.contains
            )?.path,
            source
        )
        XCTAssertEqual(
            TerminalLinkRouter.url(
                from: "../README.md",
                clickedRowText: nil,
                workingDirectory: workingDirectory,
                pathExists: existingPaths.contains
            )?.path,
            readme
        )
        XCTAssertNil(
            TerminalLinkRouter.url(
                from: "ssh://example.com",
                clickedRowText: nil,
                workingDirectory: workingDirectory,
                pathExists: existingPaths.contains
            )
        )
    }

    func testTerminalLinkRouterRejectsSelectedProseAndMissingPaths() {
        let workingDirectory = URL(fileURLWithPath: "/workspace/project")

        XCTAssertNil(
            TerminalLinkRouter.url(
                from: "impeccable document",
                clickedRowText: nil,
                workingDirectory: workingDirectory,
                pathExists: { _ in false }
            )
        )
        XCTAssertNil(
            TerminalLinkRouter.url(
                from: "/impeccable document",
                clickedRowText: nil,
                pathExists: { _ in false }
            )
        )
    }

    func testTerminalLinkRouterOnlyFallsBackForExplicitExternalURLs() {
        XCTAssertEqual(
            TerminalLinkRouter.externalURL(from: "mailto:team@example.com")?.absoluteString,
            "mailto:team@example.com"
        )
        XCTAssertNil(TerminalLinkRouter.externalURL(from: "impeccable document"))
        XCTAssertNil(TerminalLinkRouter.externalURL(from: "file:///tmp/missing.txt"))
        XCTAssertNil(TerminalLinkRouter.externalURL(from: "https://example.com"))
    }

    func testTerminalLinkRouterUsesTheClickedRowWhenAdjacentPathsAreJoined() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = directory.appendingPathComponent("first-video.mp4")
        let second = directory.appendingPathComponent("second-video.mp4")
        XCTAssertTrue(FileManager.default.createFile(atPath: first.path, contents: Data()))
        XCTAssertTrue(FileManager.default.createFile(atPath: second.path, contents: Data()))

        let joinedLink = "\(first.path)-\(second.path)"
        XCTAssertEqual(
            TerminalLinkRouter.url(
                from: joinedLink,
                clickedRowText: "- \(first.path)"
            )?.path,
            first.path
        )
        XCTAssertEqual(
            TerminalLinkRouter.url(
                from: joinedLink,
                clickedRowText: "- \(second.path)"
            )?.path,
            second.path
        )
    }

    func testTerminalLinkRouterRejectsAJoinedCandidateWhenNeitherPathExists() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let first = directory.appendingPathComponent("missing-first-video.mp4").path
        let second = directory.appendingPathComponent("missing-second-video.mp4").path
        let joinedLink = "\(first)-\(second)"

        XCTAssertNil(
            TerminalLinkRouter.url(
                from: joinedLink,
                clickedRowText: "- \(first)"
            )
        )
    }
}
