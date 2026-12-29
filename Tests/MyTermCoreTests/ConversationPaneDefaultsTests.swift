import XCTest
@testable import MyTermCore

final class ConversationPaneDefaultsTests: XCTestCase {
    private func overrides(
        _ values: [(ConversationDefaultField, ConversationAgent, String)]
    ) -> TerminalPreferencesOverrides {
        var overrides = TerminalPreferencesOverrides()
        for (field, agent, value) in values { overrides[conversation: field, agent: agent] = value }
        return overrides
    }

    func testTheSetupScriptIsCheckedOnThisMac() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { XCTAssertNoThrow(try FileManager.default.removeItem(at: folder)) }
        let script = folder.appendingPathComponent("setup.sh").path
        func problem(_ path: String) -> ConversationSetupScriptProblem? {
            ConversationServerFiles.setupScriptProblem(path)
        }

        XCTAssertEqual(problem(script), .missing(script))
        XCTAssertEqual(problem(folder.path), .folder(folder.path))
        XCTAssertTrue(FileManager.default.createFile(atPath: script, contents: Data()))
        XCTAssertEqual(problem(script), .notExecutable(script))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script)
        XCTAssertNil(problem(script))
        XCTAssertNil(problem(""))
    }

    func testEachLevelOverridesOneFieldOfOneAgent() {
        var global = TerminalPreferences.default
        global[conversation: .model, agent: .claude] = "opus"
        global[conversation: .reasoning, agent: .claude] = "high"
        global[conversation: .permissions, agent: .claude] = "plan"
        global[conversation: .model, agent: .codex] = "gpt"
        let folder = overrides([(.model, .claude, "sonnet")])
        let workspace = overrides([(.reasoning, .claude, "low"), (.permissions, .codex, "skip")])

        let inFolder = folder.applying(to: global)
        XCTAssertEqual(inFolder.conversationChoices(for: .claude),
                       ConversationStartingChoices(model: "sonnet", reasoning: "high", permissions: .plan))
        let inWorkspace = workspace.applying(to: inFolder)
        XCTAssertEqual(inWorkspace.conversationChoices(for: .claude),
                       ConversationStartingChoices(model: "sonnet", reasoning: "low", permissions: .plan))
        XCTAssertEqual(inWorkspace.conversationChoices(for: .codex),
                       ConversationStartingChoices(model: "gpt", permissions: .skip))
    }

    func testAnOverrideCanGoBackToTheAgentsDefaultOrBeRemoved() {
        var global = TerminalPreferences.default
        global[conversation: .model, agent: .claude] = "opus"
        var workspace = overrides([(.model, .claude, "")])
        XCTAssertNil(workspace.applying(to: global).conversationChoices(for: .claude).model)

        workspace[conversation: .model, agent: .claude] = nil
        XCTAssertNil(workspace.conversationDefaults)
        XCTAssertEqual(workspace.applying(to: global).conversationChoices(for: .claude).model, "opus")
    }

    func testStoredDefaultsSurviveSavingPerAgent() throws {
        var global = TerminalPreferences.default
        global[conversation: .model, agent: .claude] = "opus"
        global[conversation: .model, agent: .codex] = "gpt"
        global.defaultConversationAgent = .codex
        let read = try JSONDecoder().decode(TerminalPreferences.self, from: JSONEncoder().encode(global))
        XCTAssertEqual(read.conversationChoices(for: .claude).model, "opus")
        XCTAssertEqual(read.conversationChoices(for: .codex).model, "gpt")

        let workspace = overrides([(.reasoning, .codex, "low")])
        XCTAssertEqual(try JSONDecoder().decode(
            TerminalPreferencesOverrides.self, from: JSONEncoder().encode(workspace)), workspace)
    }

    func testTheWorktreeSettingAtEachLevel() throws {
        var global = TerminalPreferences.default
        global.conversationSetupScript = "/tmp/setup.sh"
        XCTAssertNil(global.conversationChoices(for: .claude).worktree)

        global.conversationWorktree = .on
        var folder = TerminalPreferencesOverrides()
        folder.conversationWorktree = .off
        var workspace = TerminalPreferencesOverrides()
        workspace.conversationWorktree = .script

        XCTAssertEqual(global.conversationChoices(for: .codex).worktree, true)
        XCTAssertEqual(folder.applying(to: global).conversationChoices(for: .claude).worktree, false)
        XCTAssertNil(workspace.applying(to: folder.applying(to: global)).conversationChoices(for: .claude).worktree)

        let saved = try JSONDecoder().decode(TerminalPreferences.self, from: JSONEncoder().encode(global))
        XCTAssertEqual(saved.conversationWorktree, .on)
        XCTAssertEqual(try JSONDecoder().decode(
            TerminalPreferencesOverrides.self, from: JSONEncoder().encode(folder)), folder)

        global.conversationSetupScript = ""
        XCTAssertNil(global.conversationChoices(for: .claude).worktree)
    }

    func testTheScriptsWorktreeAnswerBeatsTheSetting() {
        func worktree(script: Bool?, picked: Bool? = nil) -> Bool? {
            ConversationStartingChoices.resolve(
                agentDefault: .init(), settings: .init(worktree: true),
                script: .init(worktree: script), picked: .init(worktree: picked)).worktree
        }
        XCTAssertEqual(worktree(script: nil), true)
        XCTAssertEqual(worktree(script: false), false)
        XCTAssertEqual(worktree(script: false, picked: true), true)
    }

    func testAProfileAtEachScope() {
        var global = TerminalPreferences.default
        global[conversation: .profile, agent: .claude] = "work"
        let folder = overrides([(.profile, .claude, "client")])
        let workspace = overrides([(.profile, .claude, "")])

        XCTAssertEqual(global.conversationChoices(for: .claude).profile, "work")
        XCTAssertNil(global.conversationChoices(for: .codex).profile)
        XCTAssertEqual(folder.applying(to: global).conversationChoices(for: .claude).profile, "client")
        XCTAssertNil(workspace.applying(to: folder.applying(to: global)).conversationChoices(for: .claude).profile)
    }

    func testTheScriptsProfileBeatsTheSetting() {
        func profile(script: String?, picked: String? = nil) -> String? {
            ConversationStartingChoices.resolve(
                agentDefault: .init(), settings: .init(profile: "work"),
                script: .init(profile: script), picked: .init(profile: picked)).profile
        }
        XCTAssertEqual(profile(script: "scripted"), "scripted")
        XCTAssertEqual(profile(script: nil), "work")
        XCTAssertEqual(profile(script: "scripted", picked: "other"), "other")
    }

    func testAProfileThatIsNotOfferedIsIgnored() {
        let stored = ConversationStartingChoices(profile: "work")
        XCTAssertEqual(stored.limited(toModels: [], reasonings: [], profiles: ["work", "home"]).profile, "work")
        XCTAssertNil(stored.limited(toModels: [], reasonings: [], profiles: ["home"]).profile)
        XCTAssertNil(stored.limited(toModels: [], reasonings: [], profiles: []).profile)
    }

    func testEachLayerWinsOverTheOnesBelowIt() {
        func resolve(
            settings: ConversationStartingChoices = .init(),
            script: ConversationStartingChoices? = nil,
            picked: ConversationStartingChoices = .init()
        ) -> ConversationStartingChoices {
            .resolve(agentDefault: .init(model: "agent", reasoning: "medium", permissions: .ask),
                     settings: settings, script: script, picked: picked)
        }
        XCTAssertEqual(resolve(), .init(model: "agent", reasoning: "medium", permissions: .ask))
        XCTAssertEqual(resolve(settings: .init(model: "set", permissions: .skip)),
                       .init(model: "set", reasoning: "medium", permissions: .skip))
        XCTAssertEqual(resolve(settings: .init(model: "set", reasoning: "high"), script: .init(model: "script")),
                       .init(model: "script", reasoning: "high", permissions: .ask))
        XCTAssertEqual(
            resolve(settings: .init(model: "set"), script: .init(model: "script", permissions: .plan),
                    picked: .init(model: "picked")),
            .init(model: "picked", reasoning: "medium", permissions: .plan))
    }

    func testAChoiceTheAgentNoLongerOffersIsNotSent() {
        let stored = ConversationStartingChoices(model: "old", reasoning: "high", permissions: .plan)
        XCTAssertEqual(stored.limited(toModels: ["new"], reasonings: ["high"]),
                       .init(reasoning: "high", permissions: .plan))
        XCTAssertEqual(stored.limited(toModels: [], reasonings: []), stored)
    }
}
