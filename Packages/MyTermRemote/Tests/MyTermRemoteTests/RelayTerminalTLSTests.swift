#if os(macOS)
import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import MyTermRemote

@Test
func nativeRelayCarrierMatchesRustGenerationFormatAndDropsStaleReplies() throws {
    let generation = try #require(UUID(uuidString: "00010203-0405-0607-0809-0A0B0C0D0E0F"))
    let carrier = NativeRelayCarrier(generation: generation)
    let clientHello = Data([0x16, 0x03, 0x01])
    #expect(carrier.frame(clientHello, starts: true) == Data([1] + Array(UInt8(0)...15) + Array(clientHello)))
    #expect(carrier.serverCiphertext(carrier.frame(clientHello, starts: true)) == nil)
    #expect(carrier.serverCiphertext(carrier.frame(clientHello, starts: false)) == clientHello)
    let oldServer = NativeRelayCarrier(generation: UUID())
    #expect(carrier.serverCiphertext(oldServer.frame(clientHello, starts: false)) == nil)
}

@Test
func nativeRelayLeaseCannotReplaceAnActiveEndpointSocket() throws {
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example")))
    let account = try CloudflareRelayAccount(id: UUID(), anchor: String(repeating: "a", count: 64))
    let key = CloudflareRelayEndpointKey()
    let scope = RelayEndpointSocketLease.Scope(client: CloudflareRelayClient(relay: relay), account: account, key: key)
    let existing = try RelayEndpointSocketLease.beginLegacy(scope)
    #expect(throws: RemoteError.connectionInUse) { try RelayEndpointSocketLease.beginNative(scope) }
    RelayEndpointSocketLease.endLegacy(scope, token: existing)
    let native = try RelayEndpointSocketLease.beginNative(scope)
    defer { RelayEndpointSocketLease.endNative(scope, token: native) }
    #expect(throws: RemoteError.connectionInUse) { try RelayEndpointSocketLease.beginLegacy(scope) }
    #expect(throws: RemoteError.connectionInUse) { try RelayEndpointSocketLease.beginNative(scope) }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_RUST_RELAY_TEST_EXECUTABLE"] != nil))
func swiftRelayTLSAuthenticatesAndReachesTheRustPTYShell() async throws {
    let executable = try #require(ProcessInfo.processInfo.environment["MYTERM_RUST_RELAY_TEST_EXECUTABLE"])
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("myterm-rust-relay-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let approved = CloudflareRelayEndpointKey()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = ["--ignored", "--exact", "tests::relay_session_tests::serves_swift_relay_tls_fixture"]
    process.environment = ProcessInfo.processInfo.environment.merging([
        "MYTERM_SWIFT_RELAY_FIXTURE": directory.path,
        "MYTERM_SWIFT_RELAY_CLIENT_PUBLIC_KEY": approved.publicKey.map { String(format: "%02x", $0) }.joined(),
    ]) { _, value in value }
    try process.run()
    defer {
        try? Data().write(to: directory.appendingPathComponent("stop"))
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: directory)
    }
    let fixture = try await awaitFixture(process, directory: directory)
    let pin = try Data(fixture.serverPublicKey.utf8.chunks(of: 2).map {
        try #require(UInt8(String(decoding: $0, as: UTF8.self), radix: 16))
    })
    let carry: @Sendable (RelayTerminalTLS.Ciphertext) async throws -> Void = { wire in
        try await transferCiphertext(wire, socket: fixture.socket)
    }

    let wrongServer = CloudflareRelayEndpointKey().publicKey
    await #expect(throws: (any Error).self) {
        try await RelayTerminalTLS.withConnection(clientKey: approved, pinnedServerKey: wrongServer, carry: carry) { _ in
            Issue.record("An unpinned server reached the terminal handler")
        }
    }
    let unapproved = CloudflareRelayEndpointKey()
    await #expect(throws: (any Error).self) {
        try await RelayTerminalTLS.withConnection(clientKey: unapproved,
                                                   pinnedServerKey: pin, carry: carry) { channel in
            let client = try CloudflareCompanionTransport.connectionID(for: unapproved.endpointID)
            let owner = NativeRelayTerminalOwner(channel: channel, clientID: client)
            let sessions = try await owner.sessions()
            Issue.record("An unapproved client received owner inventory: \(sessions.count)")
        }
    }

    let actual = try await RelayTerminalTLS.withConnection(
        clientKey: approved, pinnedServerKey: pin, carry: carry
    ) { terminal in
        let client = try CloudflareCompanionTransport.connectionID(for: approved.endpointID)
        let owner = NativeRelayTerminalOwner(channel: terminal, clientID: client)
        let sessions = try await owner.sessions()
        let session = try #require(sessions.first)
        #expect(sessions.count == 1)
        let attached = try await owner.attach(sessionID: session)
        #expect(attached.controller.owner == nil)
        #expect(attached.shellPID > 0)
        #expect(attached.checkpoint?.isEmpty == false)
        try await owner.acknowledgeCheckpoint(try #require(attached.checkpointSequence))
        try await owner.setControl(true)
        try await readControl(owner, expected: client)

        let command = "printf 'swift-rust-owner=%s shell=%s\\n' \"$PPID\" \"$$\"\n"
        try await owner.sendInput(Data(command.utf8))
        let marker = "swift-rust-owner=\(fixture.ownerPID) shell=\(attached.shellPID)"
        var output = Data()
        while !String(decoding: output, as: UTF8.self).contains(marker) {
            if case .output(let fragment) = try await owner.nextEvent() {
                output.append(fragment)
                #expect(output.count <= 65_536)
            }
        }
        try await owner.setControl(false)
        try await readControl(owner, expected: nil)
        return attached.shellPID
    }
    #expect(actual > 0)
}

private struct Fixture: Decodable, Sendable {
    let socket: String
    let serverPublicKey: String
    let ownerPID: Int
}

private func awaitFixture(_ process: Process, directory: URL) async throws -> Fixture {
    let deadline = ContinuousClock.now.advanced(by: .seconds(8))
    let ready = directory.appendingPathComponent("ready")
    while process.isRunning, ContinuousClock.now < deadline {
        if let data = try? Data(contentsOf: ready), let fixture = try? JSONDecoder().decode(Fixture.self, from: data) {
            return fixture
        }
        try await Task.sleep(for: .milliseconds(15))
    }
    throw RemoteError.timedOut
}

private func transferCiphertext(_ wire: RelayTerminalTLS.Ciphertext, socket: String) async throws {
    let remote = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .connect(unixDomainSocketPath: socket) { channel in
            channel.eventLoop.makeCompletedFuture {
                try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
            }
        }
    try await remote.executeThenClose { inbound, outbound in
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for try await bytes in wire.input { try await outbound.write(bytes) }
            }
            group.addTask {
                for try await bytes in inbound { try await wire.output.write(bytes) }
            }
            defer { group.cancelAll() }
            _ = try await group.next()
        }
    }
}

private func readControl(_ owner: NativeRelayTerminalOwner, expected: UUID?) async throws {
    while true {
        if case .control(let control, let rejected) = try await owner.nextEvent() {
            #expect(!rejected)
            #expect(control.owner == expected)
            return
        }
    }
}

private extension String.UTF8View {
    func chunks(of size: Int) -> [[UInt8]] {
        let bytes = Array(self)
        return stride(from: 0, to: bytes.count, by: size).map { Array(bytes[$0..<Swift.min($0 + size, bytes.count)]) }
    }
}
#endif
