import XCTest
@testable import MyTerm

@MainActor
final class ServerAccountJoinOfflineTests: ServerAccountJoinTestCase {
    func testTheRequestIsShownWhileItWaitsAndTheSignInGoesOnlyOnStandardInput() async throws {
        let server = Server()
        let controller = ServerAccountController(commands: server)
        let session = Data("{\"accountId\":\"account\",\"session\":\"secret\"}\n".utf8)
        controller.join(join(session: session))
        for _ in 0..<500 {
            if case .awaitingApproval = controller.enrollment { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .awaitingApproval(let request) = controller.enrollment else {
            return XCTFail("\(controller.enrollment)")
        }
        XCTAssertEqual(request.code, "12345678")
        XCTAssertEqual(request.name, "Laptop (server)")
        server.approval.continuation.yield()
        await controller.waitForEnrollment()

        XCTAssertEqual(controller.enrollment, .ready(serverEndpointID: "b", signingKey: "k"))
        XCTAssertEqual(server.recorded.map(\.command), ["join-account"])
        XCTAssertEqual(server.recorded[0].input, session)
        XCTAssertFalse(server.recorded[0].arguments.joined().contains("secret"))
    }

    func testTheProcessRunnerReportsTheFirstLineWhileTheCommandRuns() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let go = directory.appendingPathComponent("go")
        let script = directory.appendingPathComponent("server")
        // Finishes only once the first line has been acted on.
        try "#!/bin/sh\necho first\nwhile [ ! -e '\(go.path)' ]; do sleep 0.05; done\necho last\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let commands = ServerAccountProcess(accountDirectory: directory, executable: { script })

        let output = try await commands.run("join-account", arguments: [], input: nil, timeout: .seconds(20)) { line in
            guard line == Data("first".utf8) else { return }
            FileManager.default.createFile(atPath: go.path, contents: nil)
        }

        XCTAssertEqual(String(decoding: output, as: UTF8.self), "first\nlast\n")
    }
}
