import Foundation
import XCTest
@testable import MyTerm

/// Codex reads the same hook format Claude Code does, so the same controller serves both. What
/// differs is the file, the event names, and the name the agent reports itself under.
@MainActor
final class CodexHooksTests: XCTestCase {
    func testCodexGetsItsOwnEventNamesAndReportsAsCodex() throws {
        let url = try makeHooksFile("{}")
        let controller = AgentHooksController(target: .codex.writing(to: url))
        controller.install()
        XCTAssertTrue(controller.isInstalled)

        let hooks = try readHooks(at: url)
        XCTAssertEqual(Set(hooks.keys), ["SessionStart", "UserPromptSubmit", "Stop", "PermissionRequest", "PreToolUse",
                                        "PostToolUse", "Interrupt", "SessionEnd"])
        XCTAssertNil(hooks["Notification"], "Notification is Claude's name for it, not Codex's")

        let stop = try XCTUnwrap(command(in: hooks, event: "Stop"))
        XCTAssertTrue(stop.contains("codex finished"))
        XCTAssertFalse(stop.contains("plutil"))
        XCTAssertTrue(stop.hasSuffix(AgentHooksController.marker))
        XCTAssertTrue(try XCTUnwrap(command(in: hooks, event: "PostToolUse")).contains("codex working"))
        XCTAssertTrue(try XCTUnwrap(command(in: hooks, event: "Interrupt")).contains("codex ready"))
        let preTool = try XCTUnwrap(hooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(preTool.first?["matcher"] as? String, "^request_user_input$")
    }

    func testRefreshingPreviousHookSetPreservesOtherToolsAndExistingDefinitions() throws {
        let url = try makeHooksFile("{}")
        let target = AgentHookTarget.codex.writing(to: url)
        let controller = AgentHooksController(target: target)
        controller.install()
        let initial = try readHooks(at: url)
        var previous = initial
        previous["PreToolUse"] = [["hooks": [["type": "command", "command": "another-tool"]]]]
        previous.removeValue(forKey: "Interrupt")
        try JSONSerialization.data(withJSONObject: ["hooks": previous, "custom": true]).write(to: url)

        controller.refresh()

        XCTAssertTrue(controller.isInstalled)
        XCTAssertEqual(try allCommands(at: url, event: "PreToolUse").first, "another-tool")
        XCTAssertEqual(initial["PermissionRequest"] as? NSArray, try readHooks(at: url)["PermissionRequest"] as? NSArray)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(root["custom"] as? Bool, true)
    }

    func testRefreshingOlderCodexHooksUpgradesIdentityParsingAndAddsSessionEnd() throws {
        let url = try makeHooksFile("{}")
        let controller = AgentHooksController(target: .codex.writing(to: url))
        controller.install()
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var hooks = try XCTUnwrap(root["hooks"] as? [String: Any])
        hooks.removeValue(forKey: "SessionEnd")
        hooks["Stop"] = [["hooks": [["type": "command", "command": "old-command " + AgentHooksController.marker]]]]
        root["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: root).write(to: url)

        controller.refresh()

        XCTAssertTrue(controller.isInstalled)
        let upgraded = try readHooks(at: url)
        XCTAssertTrue(try XCTUnwrap(command(in: upgraded, event: "Stop")).contains("myterm-agent-hook"))
        XCTAssertTrue(try XCTUnwrap(command(in: upgraded, event: "SessionEnd")).contains("codex exited"))
    }

    func testRefreshingCodexSessionEndCorrectsOnlyTheManagedTimeout() throws {
        let url = try makeHooksFile("{}")
        let controller = AgentHooksController(target: .codex.writing(to: url))
        controller.install()
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var hooks = try XCTUnwrap(root["hooks"] as? [String: Any])
        let currentCommand = try XCTUnwrap(command(in: hooks, event: "SessionEnd"))
        hooks["SessionEnd"] = [["hooks": [
            ["type": "command", "command": currentCommand, "timeout": 5],
            ["type": "command", "command": "another-tool", "timeout": 1],
        ]]]
        root["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: root).write(to: url)

        controller.refresh()

        XCTAssertTrue(controller.isInstalled)
        let upgraded = try readHooks(at: url)
        let entries = try XCTUnwrap(upgraded["SessionEnd"] as? [[String: Any]])
        let handlers = entries.flatMap { ($0["hooks"] as? [[String: Any]]) ?? [] }
        XCTAssertEqual(handlers.first { $0["command"] as? String == currentCommand }?["timeout"] as? Int, 3)
        XCTAssertEqual(handlers.first { $0["command"] as? String == "another-tool" }?["timeout"] as? Int, 1)
        let stopEntries = try XCTUnwrap(upgraded["Stop"] as? [[String: Any]])
        XCTAssertEqual((stopEntries.first?["hooks"] as? [[String: Any]])?.first?["timeout"] as? Int, 5)
    }

    func testAnotherToolsHooksInTheSameFileAreLeftAlone() throws {
        // A real hooks.json is shared: other terminals install their own reporters beside MyTerm's.
        let url = try makeHooksFile("""
        {
          "hooks": {
            "Stop": [
              { "hooks": [ { "type": "command", "command": "report-to-some-other-terminal" } ] }
            ]
          }
        }
        """)
        let controller = AgentHooksController(target: .codex.writing(to: url))
        controller.install()

        var commands = try allCommands(at: url, event: "Stop")
        XCTAssertTrue(commands.contains("report-to-some-other-terminal"))
        XCTAssertEqual(commands.count, 2)

        controller.remove()
        commands = try allCommands(at: url, event: "Stop")
        XCTAssertEqual(commands, ["report-to-some-other-terminal"])
    }

    func testTheTwoAgentsDoNotShareAFile() {
        XCTAssertNotEqual(AgentHookTarget.claude.settingsURL, AgentHookTarget.codex.settingsURL)
        XCTAssertEqual(AgentHookTarget.codex.settingsURL.lastPathComponent, "hooks.json")
        XCTAssertEqual(AgentHookTarget.claude.settingsURL.lastPathComponent, "settings.json")
    }

    private func command(in hooks: [String: Any], event: String) -> String? {
        let entries = hooks[event] as? [[String: Any]] ?? []
        return entries.compactMap { entry in
            (entry["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }.first
        }.first
    }

    private func allCommands(at url: URL, event: String) throws -> [String] {
        let hooks = try readHooks(at: url)
        let entries = hooks[event] as? [[String: Any]] ?? []
        return entries.flatMap { entry in
            (entry["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
        }
    }

    private func readHooks(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        return try XCTUnwrap(root["hooks"] as? [String: Any])
    }

    private func makeHooksFile(_ contents: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "myterm-codex-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "hooks.json", directoryHint: .notDirectory)
        try Data(contents.utf8).write(to: url)
        return url
    }
}
