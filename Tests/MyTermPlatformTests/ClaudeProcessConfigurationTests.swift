import Darwin
import Foundation
import MyTermCore
import XCTest
@testable import MyTermPlatform

final class ClaudeProcessConfigurationTests: XCTestCase {
    func testLiveConversationRecordRequiresMatchingPIDAndValidConversation() throws {
        let identifier = "5ba75b10-387d-46d0-ba1b-cbb301c1204a"
        let record = Data("""
        {"pid":123,"sessionId":"\(identifier)","cwd":"/tmp/demo"}
        """.utf8)
        let configuration = ClaudeConfiguration.directory(URL(fileURLWithPath: "/tmp/claude-demo", isDirectory: true))
        let handle = try XCTUnwrap(ClaudeProcessConfiguration.conversation(from: record, pid: 123,
                                                                           configuration: configuration))
        XCTAssertEqual(handle.sessionID, identifier)
        XCTAssertEqual(handle.workingDirectory?.path, "/tmp/demo")
        XCTAssertEqual(handle.claudeConfiguration, configuration)
        XCTAssertNil(ClaudeProcessConfiguration.conversation(from: record, pid: 124, configuration: configuration))
        let invalid = Data(#"{"pid":123,"sessionId":"not-a-uuid","cwd":"relative"}"#.utf8)
        XCTAssertNil(ClaudeProcessConfiguration.conversation(from: invalid, pid: 123, configuration: configuration))
    }

    func testReadsTheEnvironmentAfterTheArguments() throws {
        let buffer = procArgs(path: "/usr/local/bin/claude", padding: 3, arguments: ["claude", "--resume", "abc"],
                              environment: ["HOME=/Users/someone", "CLAUDE_CONFIG_DIR=/Users/someone/.claude-work",
                                            "CLAUDE_CONFIG_DIR=/ignored", "NOVALUE", "=nameless", "EMPTY="])
        let environment = try XCTUnwrap(ClaudeProcessConfiguration.arguments(fromProcArgs: buffer)?.environment)
        XCTAssertEqual(environment["CLAUDE_CONFIG_DIR"], "/Users/someone/.claude-work", "getenv returns the first definition")
        XCTAssertEqual(environment["HOME"], "/Users/someone")
        XCTAssertEqual(environment["EMPTY"], "")
        XCTAssertNil(environment["NOVALUE"])
        XCTAssertNil(environment["claude"], "an argument is never read as a variable")
    }

    func testAnArgumentThatLooksLikeAVariableStaysAnArgument() throws {
        let buffer = procArgs(path: "/bin/claude", padding: 0, arguments: ["claude", "CLAUDE_CONFIG_DIR=/spoofed"],
                              environment: [])
        let environment = try XCTUnwrap(ClaudeProcessConfiguration.arguments(fromProcArgs: buffer)?.environment)
        XCTAssertNil(environment["CLAUDE_CONFIG_DIR"])
    }

    func testABufferShorterThanItClaimsIsRejected() {
        XCTAssertNil(ClaudeProcessConfiguration.arguments(fromProcArgs: Data([1, 0])))
        XCTAssertNil(ClaudeProcessConfiguration.arguments(fromProcArgs: Data([1, 0, 0, 0] + Array("/bin/claude".utf8))),
                     "an executable path without its terminator")
        let missingArguments = procArgs(path: "/bin/claude", padding: 1, arguments: ["claude"], environment: [])
            .prefix(4 + "/bin/claude".utf8.count + 2)
        var claimsTwo = Data(missingArguments)
        claimsTwo.replaceSubrange(0..<4, with: withUnsafeBytes(of: Int32(2)) { Data($0) })
        XCTAssertNil(ClaudeProcessConfiguration.arguments(fromProcArgs: claimsTwo))
        XCTAssertNil(ClaudeProcessConfiguration.arguments(fromProcArgs: withUnsafeBytes(of: Int32(-1)) { Data($0) }))
    }

    func testTheExecutablePathIsTheNameTheProcessWasStartedAs() throws {
        let buffer = procArgs(path: "/Users/someone/.local/bin/claude", padding: 2, arguments: ["claude"], environment: [])
        let arguments = try XCTUnwrap(ClaudeProcessConfiguration.arguments(fromProcArgs: buffer))
        XCTAssertEqual(arguments.executablePath, "/Users/someone/.local/bin/claude")
        XCTAssertTrue(arguments.isClaude)
        let node = try XCTUnwrap(ClaudeProcessConfiguration.arguments(fromProcArgs:
            procArgs(path: "/usr/local/bin/node", padding: 0, arguments: ["node", "claude"], environment: [])))
        XCTAssertFalse(node.isClaude)
    }

    private func procArgs(path: String, padding: Int, arguments: [String], environment: [String]) -> Data {
        var data = withUnsafeBytes(of: Int32(arguments.count)) { Data($0) }
        data.append(contentsOf: Array(path.utf8) + [0])
        data.append(contentsOf: [UInt8](repeating: 0, count: padding))
        for entry in arguments + environment { data.append(contentsOf: Array(entry.utf8) + [0]) }
        data.append(0)
        return data
    }
}
