#if DEBUG
import Darwin
import Foundation
import XCTest
@testable import MyTermPlatform

@MainActor
final class DirectRustTerminalConnectionTests: XCTestCase {
    func testExplicitDirectConfigurationNeverFallsBackToLocal() throws {
        XCTAssertNil(try DirectRustTerminalEndpoint.configured(environment: [:]))
        XCTAssertThrowsError(try DirectRustTerminalEndpoint.configured(environment: ["MYTERM_RUST_DIRECT_CONFIG": ""]))
    }

    func testDirectEndpointRejectsConfigurationWritableByOtherUsers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("client.json")
        let endpoint: [String: Any] = [
            "host": "127.0.0.1",
            "port": 47478,
            "serverCertificateSHA256": String(repeating: "a", count: 64),
            "clientCredentialFile": directory.appendingPathComponent("credential").path,
        ]
        try JSONSerialization.data(withJSONObject: endpoint).write(to: config)
        let environment = ["MYTERM_RUST_DIRECT_CONFIG": config.path]
        XCTAssertNotNil(try DirectRustTerminalEndpoint.configured(environment: environment))
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: config.path)
        XCTAssertThrowsError(try DirectRustTerminalEndpoint.configured(environment: environment))
    }

    func testAuthenticatedSwiftClientReattachesToSameRustPTYAfterStall() async throws {
        let fixture = try DirectFixture()
        let session = UUID()
        try fixture.resetBeforeAccept()
        let idlePeer = try fixture.openTCP()
        defer { close(idlePeer) }
        let wrongPin = String(repeating: "a", count: 64)
        XCTAssertNotEqual(wrongPin, fixture.pin)

        let wrongServer = try fixture.endpoint(pin: wrongPin)
        do {
            let connection = try await wrongServer.connect()
            defer { connection.disconnect() }
            XCTFail("Connected to a server whose TLS certificate differs from the expected server")
        } catch LocalRustTerminalError.directPeer {
            // The Swift client must refuse the server before sending a terminal request.
        } catch {
            XCTFail("Wrong-pin connection returned \(error) instead of a peer error")
            return
        }

        let wrongCredential = try fixture.endpoint(credential: "wrong-credential")
        do {
            let connection = try await wrongCredential.connect()
            defer { connection.disconnect() }
            XCTFail("A client with the wrong credential reached the terminal protocol")
        } catch LocalRustTerminalError.directAdmission {
            // Rejected credentials cannot create or attach to a shell.
        } catch {
            XCTFail("Wrong-credential connection returned \(error) instead of an admission error")
            return
        }

        let endpoint = try fixture.endpoint()
        let initial = try await endpoint.connect()
        defer { initial.disconnect() }
        try initial.begin(id: session, starting: true)
        let original = try await identity(initial)
        XCTAssertEqual(original.server, UInt32(fixture.pid))
        XCTAssertTrue(initial.sendInput(Array("value=41; printf 'value=%s\\n' \"$value\"\r".utf8)[...]))
        try await receiveOutput(initial, until: "value=41\r\n")

        // One input request crosses the Direct record size. The shell counts
        // the byte values that actually arrived at its raw PTY.
        let prepare = [
            "stty raw -echo",
            #"printf '\144\151\162\145\143\164\055\162\145\141\144\171\n'"#,
            "sleep 7",
            "amount=$(dd bs=1 count=1000000 2>/dev/null | tr -cd Z | wc -c)",
            "stty sane",
            #"printf 'payload-count=%d\n' "$amount""#,
        ].joined(separator: "; ")
        XCTAssertTrue(initial.sendInput(Array((prepare + "\r").utf8)[...]))
        try await receiveOutput(initial, until: "direct-ready\n")
        let sent = ContinuousClock.now
        XCTAssertTrue(initial.sendInput(Array(repeating: 0x5a, count: 1_000_000)[...]))
        try await receiveOutput(initial, until: "payload-count=1000000\r\n")
        let drained = sent.duration(to: .now)
        XCTAssertGreaterThan(drained, .seconds(6))
        print("Direct fixture delivered all 1,000,000 input bytes after PTY backpressure lasting \(drained)")

        let flood = #"printf '%048000d\n' 0; printf 'direct-output-complete\n'"#
        XCTAssertTrue(initial.sendInput(Array((flood + "\r").utf8)[...]))
        let floodOutput = try await receiveOutput(initial, until: "direct-output-complete\r\n")
        XCTAssertNotNil(floodOutput.range(of: Data(repeating: 0x30, count: 48_000)))

        // Disabling the fixture's progress leaves TCP open and requires application liveness to fire.
        XCTAssertEqual(kill(fixture.pid, SIGSTOP), 0)
        let stalled = ContinuousClock.now
        defer { _ = kill(fixture.pid, SIGCONT) }
        do {
            while true { _ = try await initial.nextEvent(expectingReady: false) }
        } catch LocalRustTerminalError.directTimeout {
            let detection = stalled.duration(to: .now)
            print("Direct fixture silent-stall detection: \(detection)")
            XCTAssertGreaterThanOrEqual(detection, .milliseconds(3700))
            XCTAssertLessThan(detection, .seconds(7))
        }

        XCTAssertEqual(kill(fixture.pid, SIGCONT), 0)
        let resumed = ContinuousClock.now
        let reopened = try fixture.endpoint()
        XCTAssertEqual(reopened.selectionFileName, endpoint.selectionFileName)
        let reattached = try await reopened.connect()
        defer { reattached.disconnect() }
        try reattached.begin(id: session, starting: false)
        let attached = try await identity(reattached)
        print("Direct fixture reattachment: \(resumed.duration(to: .now)); session \(session), server PID \(attached.server), shell PID \(attached.shell)")
        XCTAssertEqual(attached.server, original.server)
        XCTAssertEqual(attached.shell, original.shell)
        XCTAssertTrue(reattached.sendInput(Array("printf 'value=%s\\n' \"$((value+1))\"\r".utf8)[...]))
        try await receiveOutput(reattached, until: "value=42\r\n")
        try fixture.save(DirectSelection(
            session: session, server: attached.server, owner: fixture.owner, shell: attached.shell, client: getpid()
        ))
    }

    func testRestartedSwiftProcessReattachesToSavedDirectShell() async throws {
        let fixture = try DirectFixture()
        let saved = try fixture.loadSelection()
        XCTAssertNotEqual(saved.client, getpid())
        let endpoint = try fixture.endpoint()
        let connection = try await endpoint.connect()
        defer { connection.disconnect() }
        try connection.begin(id: saved.session, starting: false)
        let attached = try await identity(connection)
        XCTAssertEqual(fixture.owner, saved.owner)
        XCTAssertNotEqual(attached.server, saved.server)
        XCTAssertEqual(attached.server, UInt32(fixture.pid))
        XCTAssertEqual(attached.shell, saved.shell)
        XCTAssertTrue(connection.sendInput(Array("printf 'value=%s\\n' \"$((value+2))\"\r".utf8)[...]))
        try await receiveOutput(connection, until: "value=43\r\n")
        print("Direct fixture client restart: session \(saved.session); Swift PID \(saved.client) to \(getpid()); frontend PID \(saved.server) to \(attached.server); owner PID \(fixture.owner), shell PID \(attached.shell)")
        let end = #"printf '%048000d\n' 0; printf 'direct-final-output\n'; exit"#
        XCTAssertTrue(connection.sendInput(Array((end + "\r").utf8)[...]))
        let finalOutput = try await receiveOutput(connection, until: "direct-final-output\r\n")
        XCTAssertNotNil(finalOutput.range(of: Data(repeating: 0x30, count: 48_000)))
        do {
            while true { _ = try await connection.nextEvent(expectingReady: false) }
        } catch LocalRustTerminalError.server(let message) {
            XCTAssertTrue(message.hasPrefix("Terminal shell ended ("), message)
        }

    }

    private func identity(_ connection: LocalRustTerminalConnection) async throws -> (server: UInt32, shell: UInt32) {
        guard case let .ready(serverPID, shellPID) = try await connection.nextEvent(expectingReady: true) else {
            throw LocalRustTerminalError.invalidMessage
        }
        return (serverPID, shellPID)
    }

    @discardableResult
    private func receiveOutput(_ connection: LocalRustTerminalConnection, until marker: String) async throws -> Data {
        var output = Data()
        let expected = Data(marker.utf8)
        while output.count < 128 * 1024 {
            guard case let .output(bytes) = try await connection.nextEvent(expectingReady: false) else {
                throw LocalRustTerminalError.invalidMessage
            }
            output.append(bytes)
            if output.range(of: expected) != nil { return output }
        }
        XCTFail("The Rust PTY did not return the expected shell output \(marker.debugDescription)")
        return output
    }

    private struct DirectSelection: Codable {
        let session: UUID
        let server: UInt32
        let owner: UInt32
        let shell: UInt32
        let client: pid_t
    }

    private struct DirectFixture {
        let directory: URL
        let pid: pid_t
        let owner: UInt32
        let port: UInt16
        let pin: String

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            guard let path = environment["MYTERM_DIRECT_FIXTURE_DIR"],
                  let pid = environment["MYTERM_DIRECT_FIXTURE_PID"].flatMap(pid_t.init),
                  pid > 1,
                  let owner = environment["MYTERM_DIRECT_FIXTURE_OWNER"].flatMap(UInt32.init),
                  let port = environment["MYTERM_DIRECT_FIXTURE_PORT"].flatMap(UInt16.init),
                  let pin = environment["MYTERM_DIRECT_FIXTURE_PIN"] else {
                throw XCTSkip("Run script/test_rust_direct.sh to start the Rust TLS/PTY fixture")
            }
            directory = URL(fileURLWithPath: path, isDirectory: true)
            self.pid = pid
            self.owner = owner
            self.port = port
            self.pin = pin
        }

        func resetBeforeAccept() throws {
            XCTAssertEqual(kill(pid, SIGSTOP), 0)
            defer { XCTAssertEqual(kill(pid, SIGCONT), 0) }
            let descriptor = try openTCP()
            defer { close(descriptor) }
            var immediate = linger(l_onoff: 1, l_linger: 0)
            guard setsockopt(descriptor, SOL_SOCKET, SO_LINGER, &immediate,
                             socklen_t(MemoryLayout.size(ofValue: immediate))) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }

        func openTCP() throws -> Int32 {
            let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == 0 { return descriptor }
            let failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            close(descriptor)
            throw failure
        }

        func save(_ selection: DirectSelection) throws {
            try JSONEncoder().encode(selection).write(to: selectionFile, options: .atomic)
        }

        func loadSelection() throws -> DirectSelection {
            try JSONDecoder().decode(DirectSelection.self, from: Data(contentsOf: selectionFile))
        }

        private var selectionFile: URL { directory.appendingPathComponent("selection.json") }

        func endpoint(pin: String? = nil, credential: String = "credential") throws -> DirectRustTerminalEndpoint {
            let configuration: [String: Any] = [
                "host": "127.0.0.1",
                "port": port,
                "serverCertificateSHA256": pin ?? self.pin,
                "clientCredentialFile": directory.appendingPathComponent(credential).path,
            ]
            let file = directory.appendingPathComponent("client.json")
            try JSONSerialization.data(withJSONObject: configuration).write(to: file, options: .atomic)
            return try XCTUnwrap(DirectRustTerminalEndpoint.configured(environment: ["MYTERM_RUST_DIRECT_CONFIG": file.path]))
        }
    }
}
#endif
