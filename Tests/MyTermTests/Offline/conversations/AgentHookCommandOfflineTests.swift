import Darwin
import Foundation
import MyTermCore
import XCTest
@testable import MyTerm

@MainActor
final class AgentHookCommandOfflineTests: AgentHookCommandTestCase {
    /// macOS lets nobody finish opening a terminal that a process still has and no server serves.
    func testATerminalWhoseServerHasGoneDoesNotHoldTheAgentUp() throws {
        var server: Int32 = -1
        var terminal: Int32 = -1
        XCTAssertEqual(openpty(&server, &terminal, nil, nil, nil), 0)
        let name = String(cString: ttyname(terminal))
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sleep")
        shell.arguments = ["60"]
        shell.standardInput = FileHandle(fileDescriptor: terminal)
        try shell.run()
        defer { shell.terminate() }
        close(terminal)
        close(server)
        try configureProcessAncestors([], reportedTTY: String(name.dropFirst("/dev/".count)))
        let began = Date()
        XCTAssertEqual(try run(stdin: #"{"session_id":"abc"}"#), "")
        XCTAssertLessThan(Date().timeIntervalSince(began), 20)
    }
}
