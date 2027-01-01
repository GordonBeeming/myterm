import Foundation
import XCTest
import os
import MyTermCore
@testable import MyTerm

@MainActor
final class MyTermBrowserRoutingTests: XCTestCase {
    /// Real compinit must write its cache outside the app, including when invoked after startup.
    func testPreparedZshEnvironmentKeepsCompletionCachesOutsideBundle() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Signed.app/Contents/Resources")
        let home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/zsh")
        let bundled = resources.appendingPathComponent("zsh")
        try FileManager.default.copyItem(at: source, to: bundled)
        let originalNames = try FileManager.default.contentsOfDirectory(atPath: bundled.path).sorted()
        let base = ["HOME": home.path, "PATH": "/usr/bin:/bin", "TERM": "xterm"]
        let overrides = try MyTermBrowserLauncher.preparedEnvironment(
            executableURL: resources.appendingPathComponent("myterm-browser"), baseEnvironment: base,
            runtimeDirectory: root.appendingPathComponent("runtime"))
        let zdotdir = try XCTUnwrap(overrides["ZDOTDIR"])
        XCTAssertFalse(zdotdir.hasPrefix(resources.path))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-ic", "autoload -Uz compinit; compinit -i"]
        process.environment = base.merging(overrides) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: zdotdir + "/.zcompdump"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: bundled.path).sorted(), originalNames)
        let common = bundled.appendingPathComponent("_myterm_common")
        let text = try String(contentsOf: common, encoding: .utf8)
        try text.replacingOccurrences(of: "# MyTerm zsh shim\n", with: "# Legacy startup shim\n")
            .write(to: common, atomically: true, encoding: .utf8)
        let legacy = try MyTermBrowserLauncher.preparedEnvironment(
            executableURL: resources.appendingPathComponent("myterm-browser"), baseEnvironment: base,
            runtimeDirectory: root.appendingPathComponent("runtime"))
        XCTAssertFalse(try XCTUnwrap(legacy["ZDOTDIR"]).hasPrefix(resources.path))
    }

    func testPaneEnvironmentLoadsAStagedClaudeActivityModAndKeepsExistingPluginDirectories() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Signed.app/Contents/Resources")
        for name in MyTermBrowserLauncher.claudeActivityModFiles {
            let file = resources.appendingPathComponent("myterm-claude-activity/\(name)")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("contents of \(name)".utf8).write(to: file)
        }
        let runtime = root.appendingPathComponent("runtime")
        let executable = resources.appendingPathComponent("myterm-browser")
        let stale = "/elsewhere/myterm-claude-activity-" + String(repeating: "0123", count: 16)
        let environment = try MyTermBrowserLauncher.preparedEnvironment(
            executableURL: executable,
            baseEnvironment: ["CLAUDE_CODE_PLUGIN_DIRS": "/users/own:" + stale, "PATH": "/usr/bin"],
            runtimeDirectory: runtime)
        let directories = try XCTUnwrap(environment["CLAUDE_CODE_PLUGIN_DIRS"]).split(separator: ":").map(String.init)
        XCTAssertEqual(directories.first, "/users/own")
        XCTAssertEqual(directories.count, 2)
        let staged = try XCTUnwrap(directories.last)
        XCTAssertTrue(staged.hasPrefix(runtime.path))
        XCTAssertEqual(try String(contentsOfFile: staged + "/hooks/register.js", encoding: .utf8), "contents of hooks/register.js")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged + "/.claude-plugin/plugin.json"))
        XCTAssertEqual(environment["CLAUDE_CODE_PLUGIN_DIR_WATCH"], "0", "the staged mod is not watched for edits")

        let fresh = try MyTermBrowserLauncher.preparedEnvironment(
            executableURL: executable, baseEnvironment: ["PATH": "/usr/bin"], runtimeDirectory: runtime)
        XCTAssertEqual(fresh["CLAUDE_CODE_PLUGIN_DIRS"], staged)

        let watching = try MyTermBrowserLauncher.preparedEnvironment(
            executableURL: executable, baseEnvironment: ["CLAUDE_CODE_PLUGIN_DIR_WATCH": "1"], runtimeDirectory: runtime)
        XCTAssertEqual(watching["CLAUDE_CODE_PLUGIN_DIR_WATCH"], "1", "a value the user set reaches the pane")

        let bare = try MyTermBrowserLauncher.preparedEnvironment(
            executableURL: root.appendingPathComponent("none/myterm-browser"), baseEnvironment: [:],
            runtimeDirectory: runtime)
        XCTAssertNil(bare["CLAUDE_CODE_PLUGIN_DIRS"])
        XCTAssertNil(bare["CLAUDE_CODE_PLUGIN_DIR_WATCH"], "with no mod staged, Claude's watch is left alone")
    }

    private func makeModResources(in root: URL, omitting omitted: String? = nil) throws -> URL {
        let resources = root.appendingPathComponent("Signed.app/Contents/Resources")
        for name in MyTermBrowserLauncher.claudeActivityModFiles where name != omitted {
            let file = resources.appendingPathComponent("myterm-claude-activity/\(name)")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("contents of \(name)".utf8).write(to: file)
        }
        return resources
    }

    func testStagingReturnsNothingWithoutAModButRefusesAPartialOne() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        XCTAssertNil(try MyTermBrowserLauncher.stageClaudeActivityMod(
            resourceDirectory: empty, runtimeDirectory: root.appendingPathComponent("runtime")))
        let partial = try makeModResources(in: root, omitting: "hooks/register.js")
        XCTAssertThrowsError(try MyTermBrowserLauncher.stageClaudeActivityMod(
            resourceDirectory: partial, runtimeDirectory: root.appendingPathComponent("runtime")))
    }

    func testStagingRefusesLinkedDestinationsAndTightensExistingModes() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = try makeModResources(in: root)
        let runtime = root.appendingPathComponent("runtime")
        let staged = try XCTUnwrap(MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime))

        let register = staged.appendingPathComponent("hooks/register.js")
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: staged.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: register.path)
        _ = try MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime)
        let directoryMode = try FileManager.default.attributesOfItem(atPath: staged.path)[.posixPermissions] as? Int
        let fileMode = try FileManager.default.attributesOfItem(atPath: register.path)[.posixPermissions] as? Int
        XCTAssertEqual(directoryMode, 0o700)
        XCTAssertEqual(fileMode, 0o600)

        let elsewhere = root.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let victim = elsewhere.appendingPathComponent("victim")
        try Data("original".utf8).write(to: victim)
        try FileManager.default.removeItem(at: register)
        try FileManager.default.createSymbolicLink(at: register, withDestinationURL: victim)
        _ = try MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime)
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "original", "a planted link is replaced, never written through")
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: register.path))

        let hooks = staged.appendingPathComponent("hooks")
        try FileManager.default.removeItem(at: hooks)
        try FileManager.default.createSymbolicLink(at: hooks, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), ["victim"])

        try FileManager.default.removeItem(at: staged)
        try FileManager.default.createSymbolicLink(at: staged, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime))
    }

    func testRestagingAnUnchangedModLeavesEveryEntryUntouched() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = try makeModResources(in: root)
        let runtime = root.appendingPathComponent("runtime")
        let staged = try XCTUnwrap(MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime))
        let entries = [runtime, staged, staged.appendingPathComponent(".claude-plugin"), staged.appendingPathComponent("hooks")]
            + MyTermBrowserLauncher.claudeActivityModFiles.map { staged.appendingPathComponent($0) }
        func changeTimes() -> [timespec] {
            entries.map { url in
                var info = stat()
                XCTAssertEqual(lstat(url.path, &info), 0, url.path)
                return info.st_ctimespec
            }
        }
        let before = changeTimes()
        // A change time has whole-second resolution on some volumes, so a chmod in the same
        // second as the first staging could go unseen without this wait.
        Thread.sleep(forTimeInterval: 1.1)
        _ = try MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime)
        let after = changeTimes()
        for (url, (old, new)) in zip(entries, zip(before, after)) {
            XCTAssertTrue(old.tv_sec == new.tv_sec && old.tv_nsec == new.tv_nsec,
                          "\(url.lastPathComponent) changed, so every Claude watching the mod reloads it")
        }
    }

    func testStagingRefusesALinkedRuntimeDirectoryAndMakesItPrivate() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = try makeModResources(in: root)
        let shared = root.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let linked = root.appendingPathComponent("linked-runtime")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: shared)
        XCTAssertThrowsError(try MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: linked))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shared.path), [], "nothing is staged through the link")

        let runtime = root.appendingPathComponent("open-runtime")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o777])
        XCTAssertNotNil(try MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: runtime.path)[.posixPermissions] as? Int, 0o700)
    }

    func testAFailedStagingDropsInheritedStagedCopiesButKeepsTheUsersPlugins() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = try makeModResources(in: root)
        let shared = root.appendingPathComponent("shared")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let linked = root.appendingPathComponent("linked-runtime")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: shared)
        let executable = resources.appendingPathComponent("myterm-browser")
        let inherited = "/parent/myterm-claude-activity-" + String(repeating: "ab12", count: 16)

        let mixed = try MyTermBrowserLauncher.preparedEnvironment(
            executableURL: executable, baseEnvironment: ["CLAUDE_CODE_PLUGIN_DIRS": "/users/own:" + inherited],
            runtimeDirectory: linked)
        XCTAssertEqual(mixed["CLAUDE_CODE_PLUGIN_DIRS"], "/users/own", "the rejected copy is not loaded through the parent's path")

        let onlyStaged = try MyTermBrowserLauncher.preparedEnvironment(
            executableURL: executable, baseEnvironment: ["CLAUDE_CODE_PLUGIN_DIRS": inherited], runtimeDirectory: linked)
        XCTAssertEqual(onlyStaged["CLAUDE_CODE_PLUGIN_DIRS"], "")

        let untouched = try MyTermBrowserLauncher.preparedEnvironment(
            executableURL: executable, baseEnvironment: ["CLAUDE_CODE_PLUGIN_DIRS": "/users/own"], runtimeDirectory: linked)
        XCTAssertNil(untouched["CLAUDE_CODE_PLUGIN_DIRS"], "nothing MyTerm staged, so the user's value passes through")
    }

    func testConcurrentStagingByTwoMyTermsBothSucceed() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = try makeModResources(in: root)
        for attempt in 0..<20 {
            let runtime = root.appendingPathComponent("runtime-\(attempt)")
            let results = OSAllocatedUnfairLock(initialState: [Result<URL?, Error>]())
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                let result = Result { try MyTermBrowserLauncher.stageClaudeActivityMod(resourceDirectory: resources, runtimeDirectory: runtime) }
                results.withLock { $0.append(result) }
            }
            let staged = try results.withLock { try $0.map { try XCTUnwrap($0.get()) } }
            XCTAssertEqual(Set(staged).count, 1, "every MyTerm loads the same staged copy")
        }
    }

    func testOnlyStagedCopiesOfTheModAreDroppedFromPluginDirectories() {
        let staged = "/elsewhere/myterm-claude-activity-" + String(repeating: "ab01", count: 16)
        let own = "/users/myterm-claude-activity-notes"
        let result = MyTermBrowserLauncher.claudePluginDirectories(
            existing: [own, staged, "/users/own"].joined(separator: ":"), adding: URL(fileURLWithPath: "/new/dir"))
        XCTAssertEqual(result, [own, "/users/own", "/new/dir"].joined(separator: ":"))
    }

    func testBrowserLauncherResolutionAndEnvironment() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appending(path: "myterm-browser", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        XCTAssertEqual(
            MyTermBrowserLauncher.executableURL(resourceURL: directory),
            launcher
        )
        XCTAssertEqual(
            MyTermBrowserLauncher.environment(
                executableURL: launcher,
                baseEnvironment: [
                    "BASH_ENV": "/tmp/original-bash-env",
                    "PATH": "/usr/local/bin:/usr/bin",
                ]
            ),
            [
                "BASH_ENV": "\(directory.path)/myterm-bash-env",
                "BROWSER": launcher.path,
                "MYTERM_OPEN_SHIM": "\(directory.path)/open",
                "MYTERM_ORIGINAL_BASH_ENV": "/tmp/original-bash-env",
                "PATH": "\(directory.path):/usr/local/bin:/usr/bin",
                MyTermBrowserLauncher.zdotdirEnvironmentKey: "\(directory.path)/zsh",
                MyTermBrowserLauncher.resourceDirectoryEnvironmentKey: directory.path,
            ]
        )

        let workspaceID = WorkspaceID()
        XCTAssertEqual(
            MyTermBrowserLauncher.environment(
                executableURL: launcher,
                workspaceID: workspaceID,
                baseEnvironment: ["PATH": "/usr/bin"]
            ),
            [
                "BASH_ENV": "\(directory.path)/myterm-bash-env",
                "BROWSER": launcher.path,
                "MYTERM_OPEN_SHIM": "\(directory.path)/open",
                "PATH": "\(directory.path):/usr/bin",
                MyTermBrowserLauncher.workspaceIDEnvironmentKey: workspaceID.description,
                MyTermBrowserLauncher.zdotdirEnvironmentKey: "\(directory.path)/zsh",
                MyTermBrowserLauncher.resourceDirectoryEnvironmentKey: directory.path,
            ]
        )

        let tabID = TabID()
        let paneID = PaneID()
        XCTAssertEqual(
            MyTermBrowserLauncher.environment(
                executableURL: launcher,
                workspaceID: workspaceID,
                tabID: tabID,
                paneID: paneID,
                baseEnvironment: ["PATH": "/usr/bin"]
            ),
            [
                "BASH_ENV": "\(directory.path)/myterm-bash-env",
                "BROWSER": launcher.path,
                "MYTERM_OPEN_SHIM": "\(directory.path)/open",
                "PATH": "\(directory.path):/usr/bin",
                MyTermBrowserLauncher.workspaceIDEnvironmentKey: workspaceID.description,
                MyTermBrowserLauncher.tabIDEnvironmentKey: tabID.description,
                MyTermBrowserLauncher.paneIDEnvironmentKey: paneID.description,
                MyTermBrowserLauncher.zdotdirEnvironmentKey: "\(directory.path)/zsh",
                MyTermBrowserLauncher.resourceDirectoryEnvironmentKey: directory.path,
            ]
        )
    }

    func testAPaneSaysOnlyThatAgentsAreNotToBeBroughtBack() {
        let launcher = URL(fileURLWithPath: "/Applications/MyTerm.app/Contents/Resources/myterm-browser")
        func value(_ resumes: Bool, inherited: [String: String] = [:]) -> String? {
            MyTermBrowserLauncher.environment(
                executableURL: launcher, baseEnvironment: inherited, resumesAgents: resumes
            )["MYTERM_RESUME_AGENTS"]
        }
        XCTAssertEqual(value(false), "off")
        XCTAssertNil(value(true))
        XCTAssertEqual(value(true, inherited: ["MYTERM_RESUME_AGENTS": "off"]), "")
    }

    func testEnvironmentReturnsEmptyWhenTheExecutableIsMissing() {
        XCTAssertEqual(
            MyTermBrowserLauncher.environment(executableURL: nil, baseEnvironment: [:]),
            [:]
        )
    }

    func testEnvironmentCarriesTheUsersRealZDOTDIROnlyWhenOneIsSet() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appending(path: "myterm-browser", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        let withoutZDOTDIR = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin"]
        )
        XCTAssertNil(withoutZDOTDIR[MyTermBrowserLauncher.originalZDOTDIREnvironmentKey])

        let withEmptyZDOTDIR = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin", "ZDOTDIR": ""]
        )
        XCTAssertNil(withEmptyZDOTDIR[MyTermBrowserLauncher.originalZDOTDIREnvironmentKey])

        let withZDOTDIR = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin", "ZDOTDIR": "/Users/example/.config/zsh"]
        )
        XCTAssertEqual(
            withZDOTDIR[MyTermBrowserLauncher.originalZDOTDIREnvironmentKey],
            "/Users/example/.config/zsh"
        )
    }

    func testEnvironmentNeverMirrorsAnotherMyTermBashShimAsTheOriginal() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appending(path: "myterm-browser", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        // Launched from a pane of an older copy: its shim is the inherited BASH_ENV, and it has
        // already resolved the user's real file into MYTERM_ORIGINAL_BASH_ENV.
        let nested = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: [
                "PATH": "/usr/bin",
                "BASH_ENV": "/Applications/myterm.app/Contents/Resources/myterm-bash-env",
                "MYTERM_ORIGINAL_BASH_ENV": "/Users/example/.bash-env",
            ]
        )
        XCTAssertEqual(nested["MYTERM_ORIGINAL_BASH_ENV"], "/Users/example/.bash-env")

        // With no resolved original, the other copy's shim is dropped rather than mirrored. Two
        // shims pointing at each other would source one another until bash ran out of stack.
        let onlyShim = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: [
                "PATH": "/usr/bin",
                "BASH_ENV": "/Applications/myterm.app/Contents/Resources/myterm-bash-env",
            ]
        )
        XCTAssertNil(onlyShim["MYTERM_ORIGINAL_BASH_ENV"])
    }

    func testEnvironmentRecognisesASymlinkToAnotherMyTermBashShim() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appending(path: "myterm-browser", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        // The other copy's shim is reached through a link whose name gives nothing away. It is
        // still a shim, and mirroring it as the original would loop the two shims.
        let otherCopy = directory.appending(path: "other/myterm-bash-env", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: otherCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repositoryShim, to: otherCopy)
        let link = directory.appending(path: "bash-env-link", directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: otherCopy)

        let environment = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin", "BASH_ENV": link.path]
        )
        XCTAssertNil(environment["MYTERM_ORIGINAL_BASH_ENV"])
    }

    func testEnvironmentRecognisesARenamedCopyOfAnotherMyTermBashShim() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appending(path: "myterm-browser", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        let renamedCopy = directory.appending(path: "other/bash_env", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: renamedCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repositoryShim, to: renamedCopy)

        let environment = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin", "BASH_ENV": renamedCopy.path]
        )
        XCTAssertNil(environment["MYTERM_ORIGINAL_BASH_ENV"])

        // A user's own file under the same directory is not a shim, whatever it is called, so it
        // is still carried through.
        let usersFile = directory.appending(path: "other/users-bash-env", directoryHint: .notDirectory)
        try Data("export MYTERM_TEST_USER_FILE=1\n".utf8).write(to: usersFile)
        let usersEnvironment = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin", "BASH_ENV": usersFile.path]
        )
        XCTAssertEqual(usersEnvironment["MYTERM_ORIGINAL_BASH_ENV"], usersFile.path)
    }

    func testBashShimRefusesToSourceASymlinkToAnotherCopyOfItself() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let otherCopy = directory.appending(path: "other/myterm-bash-env", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: otherCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repositoryShim, to: otherCopy)
        let link = directory.appending(path: "bash-env-link", directoryHint: .notDirectory)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: otherCopy)

        XCTAssertEqual(try runBashShim(original: link), 0)
    }

    func testBashShimRefusesToSourceARenamedCopyOfItself() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let renamedCopy = directory.appending(path: "other/bash_env", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: renamedCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repositoryShim, to: renamedCopy)

        XCTAssertEqual(try runBashShim(original: renamedCopy), 0)
    }

    func testBashShimRefusesToSourceAnotherCopyOfItself() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let otherCopy = directory.appending(path: "other/myterm-bash-env", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: otherCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repositoryShim, to: otherCopy)

        XCTAssertEqual(try runBashShim(original: otherCopy), 0)
    }

    func testBashShimRunsTheUsersOwnBashEnvOnceAndStillDefinesOpen() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let shim = repositoryShim
        let marker = directory.appending(path: "marker", directoryHint: .notDirectory)
        let usersFile = directory.appending(path: "users-bash-env", directoryHint: .notDirectory)
        // The user's file defines its own open too. The shim's function has to be the one that
        // wins, or a user who wraps open loses MyTerm's routing.
        try Data("""
        printf 'ran\\n' >> '\(marker.path)'
        open() { echo users-open; }

        """.utf8).write(to: usersFile)
        let output = directory.appending(path: "output", directoryHint: .notDirectory)
        FileManager.default.createFile(atPath: output.path, contents: nil)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "type open"]
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "BASH_ENV": shim.path,
            "MYTERM_ORIGINAL_BASH_ENV": usersFile.path,
            "MYTERM_OPEN_SHIM": "\(directory.path)/open",
        ]
        process.standardOutput = try FileHandle(forWritingTo: output)
        try process.run()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "ran\n", "the user's own BASH_ENV runs exactly once")
        let typed = try String(contentsOf: output, encoding: .utf8)
        XCTAssertTrue(typed.contains("open is a function"), typed)
        XCTAssertTrue(typed.contains("MYTERM_OPEN_SHIM"), "the shim's open must be the one in force, not the user's: \(typed)")
    }

    func testEnvironmentDropsTheOriginalZDOTDIRWhenItIsThisSameShimDirectory() throws {
        // MyTerm can run from inside a MyTerm pane while developing MyTerm. In that case
        // baseEnvironment's ZDOTDIR is already the shim directory this call is about to set,
        // and mirroring it as MYTERM_ORIGINAL_ZDOTDIR would point .zshenv at itself.
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appending(path: "myterm-browser", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        let sameDirectory = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin", "ZDOTDIR": "\(directory.path)/zsh"]
        )
        XCTAssertNil(sameDirectory[MyTermBrowserLauncher.originalZDOTDIREnvironmentKey])

        // A trailing slash and a redundant "./" resolve to the same directory but are not
        // string-equal, so the comparison has to standardize the paths, not compare them raw.
        let equivalentPathSpelling = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin", "ZDOTDIR": "\(directory.path)/./zsh/"]
        )
        XCTAssertNil(equivalentPathSpelling[MyTermBrowserLauncher.originalZDOTDIREnvironmentKey])

        let differentDirectory = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin", "ZDOTDIR": "\(directory.path)/zsh-elsewhere"]
        )
        XCTAssertEqual(
            differentDirectory[MyTermBrowserLauncher.originalZDOTDIREnvironmentKey],
            "\(directory.path)/zsh-elsewhere"
        )
    }

    func testEnvironmentPrefersAnInheritedOriginalZDOTDIROverTheParentsShimDirectory() throws {
        // A pane nested two MyTerm builds deep inherits ZDOTDIR pointing at the parent's own
        // shim directory, while MYTERM_ORIGINAL_ZDOTDIR already carries the true user directory
        // the parent's shim chain resolved. The grandchild must use that inherited value, not
        // mirror the parent's shim directory forward as though it were the user's own.
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appending(path: "myterm-browser", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        let nested = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: [
                "PATH": "/usr/bin",
                "ZDOTDIR": "/Applications/ParentMyTerm.app/Contents/Resources/zsh",
                "MYTERM_ORIGINAL_ZDOTDIR": "/Users/example/.config/zsh",
            ]
        )
        XCTAssertEqual(
            nested[MyTermBrowserLauncher.originalZDOTDIREnvironmentKey],
            "/Users/example/.config/zsh"
        )

        // An empty inherited value is treated as absent, falling back to ZDOTDIR as before.
        let emptyInherited = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: [
                "PATH": "/usr/bin",
                "ZDOTDIR": "/Users/example/.config/zsh",
                "MYTERM_ORIGINAL_ZDOTDIR": "",
            ]
        )
        XCTAssertEqual(
            emptyInherited[MyTermBrowserLauncher.originalZDOTDIREnvironmentKey],
            "/Users/example/.config/zsh"
        )
    }

    func testEnvironmentKnowsAnotherBuildsShimDirectoryByItsMarkerNotByFileName() throws {
        // A pane whose shell is not zsh never resolves MYTERM_ORIGINAL_ZDOTDIR, so a MyTerm
        // launched from it inherits the parent's shim directory as ZDOTDIR. The launcher must
        // recognise that directory as a shim by the first line of its _myterm_common and leave
        // it out, while a user's own ZDOTDIR that merely holds a helper of the same name is
        // still carried forward as theirs.
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let launcher = directory.appending(path: "myterm-browser", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        let otherShimDirectory = directory.appending(path: "OtherMyTerm.app/Contents/Resources/zsh", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: otherShimDirectory, withIntermediateDirectories: true)
        try Data("\(MyTermBrowserLauncher.zshShimMarker)\n# shellcheck shell=bash\n".utf8)
            .write(to: otherShimDirectory.appending(path: MyTermBrowserLauncher.zshCommonShimFileName, directoryHint: .notDirectory))
        let otherBuild = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin", "ZDOTDIR": otherShimDirectory.path]
        )
        XCTAssertNil(otherBuild[MyTermBrowserLauncher.originalZDOTDIREnvironmentKey])

        let userDirectory = directory.appending(path: "config/zsh", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: userDirectory, withIntermediateDirectories: true)
        try Data("# my own helper, nothing to do with MyTerm\n".utf8)
            .write(to: userDirectory.appending(path: MyTermBrowserLauncher.zshCommonShimFileName, directoryHint: .notDirectory))
        let userHelper = MyTermBrowserLauncher.environment(
            executableURL: launcher,
            baseEnvironment: ["PATH": "/usr/bin", "ZDOTDIR": userDirectory.path]
        )
        XCTAssertEqual(userHelper[MyTermBrowserLauncher.originalZDOTDIREnvironmentKey], userDirectory.path)

        // The shipped shim is what the marker has to match, or the launcher and the shim
        // disagree about which directories are MyTerm's.
        let shippedShim = repositoryRoot.appending(path: "Resources/zsh", directoryHint: .isDirectory)
        XCTAssertTrue(MyTermBrowserLauncher.isZshShimDirectory(atPath: shippedShim.path))
        XCTAssertFalse(MyTermBrowserLauncher.isZshShimDirectory(atPath: directory.path))
    }

    func testBrowserRoutesRoundTripCompleteURLsIndependently() throws {
        let workspaceID = WorkspaceID()
        let tabID = TabID()
        let paneID = PaneID()
        let urls = [
            try XCTUnwrap(URL(string: "https://example.com/a%2Fb?q=one%20two&emoji=%F0%9F%9A%80#fragment%2Fvalue")),
            try XCTUnwrap(URL(string: "http://localhost:3000/über?value=%25&other=two")),
        ]

        for url in urls {
            let route = try XCTUnwrap(MyTermBrowserLauncher.browserRoute(for: workspaceID, url: url))
            XCTAssertEqual(
                MyTermBrowserLauncher.browserDestination(from: route),
                .init(workspaceID: workspaceID, url: url)
            )
            let paneRoute = try XCTUnwrap(
                MyTermBrowserLauncher.browserRoute(
                    for: workspaceID,
                    tabID: tabID,
                    paneID: paneID,
                    url: url
                )
            )
            XCTAssertEqual(
                MyTermBrowserLauncher.browserDestination(from: paneRoute),
                .init(workspaceID: workspaceID, tabID: tabID, paneID: paneID, url: url)
            )
        }
    }

    func testBrowserLauncherSendsWebURLsToItsContainingAppAndOtherURLsToTheSystem() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let appBundle = directory.appending(path: "myterm-dev.app", directoryHint: .isDirectory)
        let resources = appBundle.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let launcher = resources.appending(path: "myterm-browser", directoryHint: .notDirectory)
        try FileManager.default.copyItem(at: repositoryRoot.appending(path: "Resources/myterm-browser"), to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        let recorder = directory.appending(path: "record-open", directoryHint: .notDirectory)
        try Data(
            "#!/bin/sh\nprintf '%s\\n' \"$@\" >> \"$MYTERM_CAPTURE_PATH\"\nprintf '%s\\n' '--MYTERM-END--' >> \"$MYTERM_CAPTURE_PATH\"\n".utf8
        ).write(to: recorder)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recorder.path)

        let webCapture = directory.appending(path: "web.txt", directoryHint: .notDirectory)
        let workspaceID = WorkspaceID()
        let tabID = TabID()
        let paneID = PaneID()
        let firstURL = try XCTUnwrap(URL(string: "https://example.com/docs?q=one%20two#fragment"))
        let secondURL = try XCTUnwrap(URL(string: "http://localhost:3000/über?value=%25"))
        try runLauncher(
            launcher,
            arguments: [firstURL.absoluteString, secondURL.absoluteString],
            recorder: recorder,
            capture: webCapture,
            workspaceID: workspaceID.description,
            tabID: tabID.description,
            paneID: paneID.description
        )
        let webBatches = try capturedBatches(at: webCapture)
        XCTAssertEqual(webBatches.count, 2)
        XCTAssertEqual(webBatches[0], [
            "-g",
            "-a",
            appBundle.path,
            try XCTUnwrap(
                MyTermBrowserLauncher.browserRoute(
                    for: workspaceID,
                    tabID: tabID,
                    paneID: paneID,
                    url: firstURL
                )
            ).absoluteString,
        ])
        XCTAssertEqual(webBatches[1], [
            "-g",
            "-a",
            appBundle.path,
            try XCTUnwrap(
                MyTermBrowserLauncher.browserRoute(
                    for: workspaceID,
                    tabID: tabID,
                    paneID: paneID,
                    url: secondURL
                )
            ).absoluteString,
        ])

        let directCapture = directory.appending(path: "direct.txt", directoryHint: .notDirectory)
        try runLauncher(
            launcher,
            arguments: [firstURL.absoluteString],
            recorder: recorder,
            capture: directCapture
        )
        // No workspaceID means this hands over an ordinary URL rather than a myterm://browser
        // route, so the delegate cannot tell it apart from a link another app handed to MyTerm
        // directly - which genuinely should activate. -g cannot hold on this path, so it is not
        // claimed here.
        XCTAssertEqual(try capturedBatches(at: directCapture), [[
            "-a",
            appBundle.path,
            firstURL.absoluteString,
        ]])

        let systemCapture = directory.appending(path: "system.txt", directoryHint: .notDirectory)
        try runLauncher(
            launcher,
            arguments: ["file:///tmp/report.html"],
            recorder: recorder,
            capture: systemCapture,
            workspaceID: workspaceID.description
        )
        XCTAssertEqual(try capturedBatches(at: systemCapture), [["file:///tmp/report.html"]])
    }

    func testOpenShimCapturesWebURLsAndPreservesNonWebOpenBehavior() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let appBundle = directory.appending(path: "myterm-dev.app", directoryHint: .isDirectory)
        let resources = appBundle.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        for name in ["myterm-browser", "open", "myterm-bash-env"] {
            let destination = resources.appending(path: name, directoryHint: .notDirectory)
            try FileManager.default.copyItem(at: repositoryRoot.appending(path: "Resources/\(name)"), to: destination)
            if name != "myterm-bash-env" {
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
            }
        }

        let recorder = directory.appending(path: "record-open", directoryHint: .notDirectory)
        try Data(
            "#!/bin/sh\nprintf '%s\\n' \"$@\" >> \"$MYTERM_CAPTURE_PATH\"\nprintf '%s\\n' '--MYTERM-END--' >> \"$MYTERM_CAPTURE_PATH\"\n".utf8
        ).write(to: recorder)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recorder.path)

        let workspaceID = WorkspaceID()
        let tabID = TabID()
        let paneID = PaneID()
        let webURL = try XCTUnwrap(URL(string: "http://localhost:17877/browse?path=%2Ftmp%2FREADME.md"))
        let webCapture = directory.appending(path: "open-web.txt", directoryHint: .notDirectory)
        try runLauncher(
            resources.appending(path: "open", directoryHint: .notDirectory),
            arguments: [webURL.absoluteString],
            recorder: recorder,
            capture: webCapture,
            workspaceID: workspaceID.description,
            tabID: tabID.description,
            paneID: paneID.description
        )
        XCTAssertEqual(try capturedBatches(at: webCapture), [[
            "-g",
            "-a",
            appBundle.path,
            try XCTUnwrap(
                MyTermBrowserLauncher.browserRoute(
                    for: workspaceID,
                    tabID: tabID,
                    paneID: paneID,
                    url: webURL
                )
            ).absoluteString,
        ]])

        let bashCapture = directory.appending(path: "bash-env-web.txt", directoryHint: .notDirectory)
        try runLauncher(
            URL(fileURLWithPath: "/bin/bash"),
            arguments: ["-c", "open \"$1\"", "myterm-bash-env-test", webURL.absoluteString],
            recorder: recorder,
            capture: bashCapture,
            workspaceID: workspaceID.description,
            tabID: tabID.description,
            paneID: paneID.description,
            bashEnvironmentURL: resources.appending(path: "myterm-bash-env", directoryHint: .notDirectory),
            openShimURL: resources.appending(path: "open", directoryHint: .notDirectory)
        )
        XCTAssertEqual(try capturedBatches(at: bashCapture), try capturedBatches(at: webCapture))

        let fileCapture = directory.appending(path: "open-file.txt", directoryHint: .notDirectory)
        try runLauncher(
            resources.appending(path: "open", directoryHint: .notDirectory),
            arguments: ["file:///tmp/report.html"],
            recorder: recorder,
            capture: fileCapture
        )
        XCTAssertEqual(try capturedBatches(at: fileCapture), [["file:///tmp/report.html"]])
    }

    func testURLDispatcherQueuesLaunchURLsThenReusesTheConnectedHandler() throws {
        let dispatcher = MyTermURLDispatcher()
        let handler = CapturingURLHandler()
        let queuedURL = try XCTUnwrap(URL(string: "https://example.com/queued"))
        let liveURL = try XCTUnwrap(URL(string: "http://localhost:5173/live"))

        dispatcher.dispatch([queuedURL])
        dispatcher.connect(handler: handler)
        dispatcher.dispatch([liveURL])

        XCTAssertEqual(handler.batches, [[queuedURL], [liveURL]])
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private var repositoryShim: URL {
        repositoryRoot.appending(path: "Resources/myterm-bash-env", directoryHint: .notDirectory)
    }

    /// Runs a real bash with the repository's shim as BASH_ENV and `original` as the file the
    /// shim is told is the user's own, and returns bash's termination status. A shim that sources
    /// another copy of itself never comes back with 0: the two source each other until bash runs
    /// out of stack.
    private func runBashShim(original: URL) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "exit 0"]
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "BASH_ENV": repositoryShim.path,
            "MYTERM_ORIGINAL_BASH_ENV": original.path,
        ]
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "MyTermBrowserRoutingTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func runLauncher(
        _ launcher: URL,
        arguments: [String],
        recorder: URL,
        capture: URL,
        workspaceID: String? = nil,
        tabID: String? = nil,
        paneID: String? = nil,
        bashEnvironmentURL: URL? = nil,
        openShimURL: URL? = nil
    ) throws {
        let process = Process()
        process.executableURL = launcher
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment.merging([
            "MYTERM_OPEN_COMMAND": recorder.path,
            "MYTERM_SYSTEM_OPEN_COMMAND": recorder.path,
            "MYTERM_CAPTURE_PATH": capture.path,
        ]) { _, override in override }
        environment.removeValue(forKey: MyTermBrowserLauncher.workspaceIDEnvironmentKey)
        environment.removeValue(forKey: MyTermBrowserLauncher.tabIDEnvironmentKey)
        environment.removeValue(forKey: MyTermBrowserLauncher.paneIDEnvironmentKey)
        if let workspaceID {
            environment[MyTermBrowserLauncher.workspaceIDEnvironmentKey] = workspaceID
        }
        if let tabID {
            environment[MyTermBrowserLauncher.tabIDEnvironmentKey] = tabID
        }
        if let paneID {
            environment[MyTermBrowserLauncher.paneIDEnvironmentKey] = paneID
        }
        if let bashEnvironmentURL {
            environment["BASH_ENV"] = bashEnvironmentURL.path
        }
        if let openShimURL {
            environment["MYTERM_OPEN_SHIM"] = openShimURL.path
        }
        process.environment = environment
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private func capturedBatches(at url: URL) throws -> [[String]] {
        var batches = [[String]]()
        var current = [String]()
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") {
            if line == "--MYTERM-END--" {
                batches.append(current)
                current.removeAll()
            } else {
                current.append(String(line))
            }
        }
        return batches
    }
}

@MainActor
private final class CapturingURLHandler: MyTermURLHandling {
    private(set) var batches = [[URL]]()

    func open(_ urls: [URL]) {
        batches.append(urls)
    }
}
