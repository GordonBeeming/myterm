#if DEBUG
import AppKit
import Darwin
import Foundation
import SwiftTerm
import XCTest
@testable import MyTermPlatform

/// What `DirectRustTerminalConnectionTests` and `DirectRustTerminalConnectionOfflineTests` share.
@MainActor
class DirectRustTerminalConnectionTestCase: XCTestCase {
    func identity(_ connection: LocalRustTerminalConnection) async throws -> (server: UInt32, shell: UInt32) {
        guard case let .ready(serverPID, shellPID) = try await connection.nextEvent(expectingReady: true) else {
            throw LocalRustTerminalError.invalidMessage
        }
        return (serverPID, shellPID)
    }

    @discardableResult
    func receiveOutput(_ connection: LocalRustTerminalConnection, until marker: String) async throws -> Data {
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

    struct DirectSelection: Codable {
        let session: UUID
        let server: UInt32
        let owner: UInt32
        let shell: UInt32
        let client: pid_t
    }

    struct DirectFixture {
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

@MainActor
final class DirectRustTerminalConnectionTests: DirectRustTerminalConnectionTestCase {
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
}
#endif
