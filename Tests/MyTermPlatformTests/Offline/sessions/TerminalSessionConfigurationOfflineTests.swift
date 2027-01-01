import AppKit
import MyTermCore
import SwiftTerm
import XCTest
@testable import MyTermPlatform

final class TerminalSessionConfigurationOfflineTests: XCTestCase {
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
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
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
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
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
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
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
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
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

    @MainActor
    func testForegroundProcessDetectionIgnoresIdleShellAndFindsActiveJob() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "myterm-foreground-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "HISTFILE=/dev/null\n".write(to: root.appending(path: ".zshrc"), atomically: true, encoding: .utf8)
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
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
}
