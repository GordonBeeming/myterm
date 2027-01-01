import XCTest
@testable import MyTerm

@MainActor
final class ServerAccountTests: XCTestCase {
    private actor Commands: ServerAccountCommanding {
        private(set) var calls: [(command: String, arguments: [String], input: Data?)] = []
        private var failures: [String: String] = [:]
        private let outputs = [
            "adopt-account": #"{"state":"enrolling"}"#,
            "enroll-self": #"{"state":"ready","serverEndpointID":"abc","signingKey":"k"}"#,
            "devices": #"{"devices":[{"id":"abc","name":"This Mac","kind":"server","current":true}]}"#,
            "approve": #"{"device":"def","name":"Phone"}"#,
            "remove-device": #"{"removed":"def","layoutKeyGeneration":2}"#,
        ]

        func fail(_ command: String, with message: String?) { failures[command] = message }

        func run(_ command: String, arguments: [String], input: Data?, timeout: Duration) async throws -> Data {
            calls.append((command, arguments, input))
            if let message = failures[command] { throw ServerAccountError(message: message) }
            return Data((outputs[command] ?? "").utf8)
        }

        var names: [String] { calls.map(\.command) }
    }

    private let adoption = ServerAccountAdoption(relayURL: "https://relay.example", accountID: "a", anchor: "n",
        authorityDirectory: "/tmp/authority", founderSeed: "seed-secret", name: "Mac")

    func testALinkedMacAdoptsThenEnrolsWithTheSeedOnlyOnStandardInput() async throws {
        let commands = Commands()
        let server = ServerAccountController(commands: commands)

        server.enroll(adoption)
        await server.waitForEnrollment()

        XCTAssertEqual(server.enrollment, .ready(serverEndpointID: "abc", signingKey: "k"))
        let calls = await commands.calls
        XCTAssertEqual(calls.map(\.command), ["adopt-account", "enroll-self", "devices"])
        XCTAssertFalse(calls.flatMap(\.arguments).contains("seed-secret"))
        let input = try XCTUnwrap(calls.first?.input)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: input) as? [String: String])
        XCTAssertEqual(sent, ["relayURL": "https://relay.example", "accountID": "a", "anchor": "n",
                              "authorityDirectory": "/tmp/authority", "founderSeed": "seed-secret", "name": "Mac"])
        XCTAssertEqual(server.devices.map(\.name), ["This Mac"])
    }

    func testAReconnectDoesNotRepeatAFinishedEnrollment() async {
        let commands = Commands()
        let server = ServerAccountController(commands: commands)
        server.enroll(adoption)
        await server.waitForEnrollment()

        server.enroll(adoption)
        await server.waitForEnrollment()

        let names = await commands.names
        XCTAssertEqual(names.filter { $0 == "enroll-self" }.count, 1)
    }

    func testAFailureIsShownInTheServersWordsAndTryAgainResumes() async {
        let commands = Commands()
        await commands.fail("enroll-self", with: "The relay could not be reached.")
        let server = ServerAccountController(commands: commands)
        server.enroll(adoption)
        await server.waitForEnrollment()
        XCTAssertEqual(server.enrollment, .failed("The relay could not be reached."))

        await commands.fail("enroll-self", with: nil)
        server.retry()
        await server.waitForEnrollment()

        XCTAssertTrue(server.isReady)
    }

    func testApprovalSendsTheCodeOnStandardInput() async throws {
        let commands = Commands()
        let server = ServerAccountController(commands: commands)

        let approval = try await server.approve(requestID: "request", code: "12345678")

        XCTAssertEqual(approval.name, "Phone")
        let calls = await commands.calls
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.arguments, ["request"])
        XCTAssertEqual(call.input, Data("12345678\n".utf8))
    }

    func testTheProcessRunnerPassesInputAndReportsTheErrorSentence() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("server-account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("fake-server")
        try Data("""
        #!/bin/sh
        if [ "$2" = status ]; then cat; printf ' %s %s' "$1" "$3"; exit 0; fi
        echo 'MyTerm local terminal: No account is set up in this folder.' >&2
        exit 1
        """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let runner = ServerAccountProcess(accountDirectory: directory, executable: { script })

        let output = try await runner.run("status", arguments: [], input: Data("hello".utf8), timeout: .seconds(10))
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "hello enrollment \(directory.path)")
        do {
            _ = try await runner.run("devices", arguments: [], input: nil, timeout: .seconds(10))
            XCTFail("a failing command must throw")
        } catch {
            XCTAssertEqual(error.localizedDescription, "No account is set up in this folder.")
        }
    }
}

/// Adding a second Mac's server to the account.
@MainActor
final class ServerAccountJoinTests: XCTestCase {
    private final class Server: ServerAccountCommanding, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [(command: String, arguments: [String], input: Data?)] = []
        private let refusesSharedSignIn: Bool
        let approval = AsyncStream<Void>.makeStream()

        init(refusesSharedSignIn: Bool = false) { self.refusesSharedSignIn = refusesSharedSignIn }

        var recorded: [(command: String, arguments: [String], input: Data?)] {
            lock.withLock { calls.filter { $0.command != "devices" } }
        }

        func run(_ command: String, arguments: [String], input: Data?, timeout: Duration) async throws -> Data {
            Data(#"{"devices":[]}"#.utf8)
        }

        func run(_ command: String, arguments: [String], input: Data?, timeout: Duration,
                 firstLine: @escaping @Sendable (Data) -> Void) async throws -> Data {
            lock.withLock { calls.append((command, arguments, input)) }
            if refusesSharedSignIn, arguments.contains("--session-stdin") {
                throw ServerAccountError(message: "The sign-in was not accepted. Sign in again.")
            }
            firstLine(Data(#"{"requestID":"request","code":"12345678","expiresAt":2000000000000}"#.utf8))
            for await _ in approval.stream { break }
            return Data("{}\n{\"state\":\"ready\",\"serverEndpointID\":\"b\",\"signingKey\":\"k\"}\n".utf8)
        }
    }

    private func join(session: Data?) -> ServerAccountJoin {
        ServerAccountJoin(relayURL: "https://relay.example.test", accountID: "account", name: "Laptop (server)",
                          session: session, interactive: true)
    }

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

    func testARefusedSharedSignInFallsBackToTheServersOwn() async {
        let server = Server(refusesSharedSignIn: true)
        let controller = ServerAccountController(commands: server)
        server.approval.continuation.yield()
        controller.join(join(session: Data("{}\n".utf8)))
        await controller.waitForEnrollment()

        XCTAssertEqual(server.recorded.map { $0.arguments.contains("--session-stdin") }, [true, false])
        XCTAssertTrue(controller.isReady)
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
