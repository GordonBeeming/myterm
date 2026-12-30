import Foundation
import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTerm

@MainActor
final class CompanionConversationTunnelTests: XCTestCase {
    private var control: FakeConversationHostControl!
    private var hosts: [FakeConversationHost] = []
    private var sent: [ConversationTunnelParameters] = []
    private var allowsCreating = true
    private var isAvailable = true

    override func setUp() async throws {
        control = FakeConversationHostControl()
    }

    override func tearDown() async throws {
        control.release()
    }

    private func makeTunnel(deliver: CompanionConversationTunnel.Deliver? = nil) -> CompanionConversationTunnel {
        CompanionConversationTunnel(
            connectionID: UUID(), peerName: "Paired phone",
            makeTransport: {
                guard self.isAvailable else { return nil }
                let host = FakeConversationHost(self.control)
                self.hosts.append(host)
                return host
            },
            allowsCreating: { self.allowsCreating },
            deliver: deliver ?? { self.sent.append($0) })
    }

    private func frame(_ body: some ConversationRequestBody, stream: UUID,
                       id: String = UUID().uuidString) throws -> ConversationTunnelParameters {
        let frame = try ConversationFrameCodec.frame(body, id: id)
        return ConversationTunnelParameters(
            streamID: stream, action: .frame, kind: frame.kind, payload: frame.payload)
    }

    private func hello(_ stream: UUID) throws -> ConversationTunnelParameters {
        try frame(ConversationRequest.Hello(client: ConversationClientInfo(name: "Phone", kind: .iphone)),
                  stream: stream)
    }

    private var requestKinds: [UInt8] { control.frames.map(\.kind) }

    func testOpeningAnswersConnectedAndRepliesComeBack() async throws {
        let tunnel = makeTunnel()
        let stream = UUID()
        tunnel.handle(ConversationTunnelParameters(streamID: stream, action: .open))
        try await waitUntil { self.sent.first?.action == .connected }
        tunnel.handle(try hello(stream))

        try await waitUntil { self.sent.contains { $0.kind == ConversationReplyKind.helloOk.rawValue } }
        XCTAssertEqual(sent.map(\.streamID), sent.map { _ in stream })
    }

    func testConversationsThatAreNotAvailableAreClosedAtOnce() async throws {
        isAvailable = false
        let tunnel = makeTunnel()
        tunnel.handle(ConversationTunnelParameters(streamID: UUID(), action: .open))

        try await waitUntil { self.sent.map(\.action) == [.close] }
        XCTAssertFalse(tunnel.isOpen)
    }

    func testACreateIsRefusedWithTheSettingOffAndNotPassedOn() async throws {
        allowsCreating = false
        let tunnel = makeTunnel()
        let stream = UUID()
        tunnel.handle(ConversationTunnelParameters(streamID: stream, action: .open))
        try await waitUntil { !self.sent.isEmpty }
        tunnel.handle(try hello(stream))
        tunnel.handle(try frame(
            ConversationRequest.Create(agent: .scripted, baseFolder: "/tmp", folder: "/tmp"),
            stream: stream, id: "create-1"))

        try await waitUntil { self.sent.contains { $0.kind == ConversationReplyKind.error.rawValue } }
        let refusal = try XCTUnwrap(sent.first { $0.kind == ConversationReplyKind.error.rawValue })
        let reply = try JSONDecoder().decode(ConversationErrorReply.self, from: refusal.payload)
        XCTAssertEqual(reply.id, "create-1")
        XCTAssertEqual(reply.code, .disabled)
        XCTAssertFalse(requestKinds.contains(ConversationRequestKind.create.rawValue))
    }

    func testTheHostHearsThePairedNameNotTheOneClaimed() async throws {
        let tunnel = makeTunnel()
        let stream = UUID()
        tunnel.handle(ConversationTunnelParameters(streamID: stream, action: .open))
        try await waitUntil { !self.sent.isEmpty }
        tunnel.handle(try frame(ConversationRequest.Hello(
            client: ConversationClientInfo(name: "Gordon's Mac", kind: .mac)), stream: stream, id: "hello-1"))

        try await waitUntil { !self.control.frames.isEmpty }
        struct Hello: Decodable { let id: String; let `protocol`: Int; let client: ConversationClientInfo }
        let hello = try JSONDecoder().decode(Hello.self, from: control.frames[0].payload)
        XCTAssertEqual(hello.id, "hello-1")
        XCTAssertEqual(hello.protocol, ConversationProtocol.version)
        XCTAssertEqual(hello.client, ConversationClientInfo(name: "Paired phone", kind: .iphone))
    }

    func testAMessageNamingImagesOnThisMacIsRefusedAndOneWithoutPasses() async throws {
        let tunnel = makeTunnel()
        let stream = UUID()
        tunnel.handle(ConversationTunnelParameters(streamID: stream, action: .open))
        try await waitUntil { !self.sent.isEmpty }
        tunnel.handle(try hello(stream))
        tunnel.handle(try frame(ConversationRequest.Send(
            conversation: "one", text: "[Image 1]", images: [ConversationImage(name: "Image 1", path: "/etc/hosts")]),
            stream: stream, id: "send-1"))
        tunnel.handle(try frame(ConversationRequest.Send(conversation: "one", text: "a/b", steer: true),
                                stream: stream, id: "send-2"))

        try await waitUntil { self.control.frames.count == 2 }
        struct Send: Decodable { let id: String; let text: String; let steer: Bool }
        let passed = try JSONDecoder().decode(Send.self, from: control.frames[1].payload)
        XCTAssertEqual(passed.id, "send-2")
        XCTAssertEqual(passed.text, "a/b")
        XCTAssertTrue(passed.steer)
        let refusal = try XCTUnwrap(sent.first { $0.kind == ConversationReplyKind.error.rawValue })
        let reply = try JSONDecoder().decode(ConversationErrorReply.self, from: refusal.payload)
        XCTAssertEqual(reply.id, "send-1")
        XCTAssertEqual(reply.code, .invalid)
    }

    func testAfterAReconnectEverythingBeforeTheNextHelloIsDropped() async throws {
        let tunnel = makeTunnel()
        let stream = UUID()
        tunnel.handle(ConversationTunnelParameters(streamID: stream, action: .open))
        try await waitUntil { !self.sent.isEmpty }
        tunnel.handle(try hello(stream))
        try await waitUntil { self.control.frames.count == 1 }
        hosts[0].drop()
        hosts[0].reconnect()
        try await waitUntil { self.sent.filter { $0.action == .connected }.count == 2 }

        tunnel.handle(try frame(ConversationRequest.List(), stream: stream))
        tunnel.handle(try hello(stream))

        try await waitUntil { self.control.frames.count == 2 }
        XCTAssertEqual(requestKinds, [ConversationRequestKind.hello.rawValue, ConversationRequestKind.hello.rawValue])
        XCTAssertTrue(sent.contains { $0.action == .disconnected })
    }

    func testAStalledHostClosesOnlyTheTunnelWhenItsQueueFills() async throws {
        control.hold()
        let tunnel = makeTunnel()
        let stream = UUID()
        tunnel.handle(ConversationTunnelParameters(streamID: stream, action: .open))
        try await waitUntil { !self.sent.isEmpty }
        tunnel.handle(try hello(stream))
        // Every call returns at once, however long the host takes.
        for _ in 0..<80 { tunnel.handle(try frame(ConversationRequest.List(), stream: stream)) }

        try await waitUntil { self.sent.contains { $0.action == .close } }
        XCTAssertFalse(tunnel.isOpen)
    }

    func testTearingDownDoesNotWaitForTheCloseToBeDelivered() async throws {
        let never = AsyncStream<Void> { _ in }
        let tunnel = makeTunnel { parameters in
            self.sent.append(parameters)
            for await _ in never {}
        }
        tunnel.handle(ConversationTunnelParameters(streamID: UUID(), action: .open))
        try await waitUntil { self.sent.count == 1 }

        tunnel.tearDown()

        XCTAssertFalse(tunnel.isOpen)
    }

    func testAMessageForAnotherStreamIsIgnored() async throws {
        let tunnel = makeTunnel()
        tunnel.handle(ConversationTunnelParameters(streamID: UUID(), action: .open))
        try await waitUntil { !self.sent.isEmpty }
        tunnel.handle(try hello(UUID()))
        tunnel.handle(ConversationTunnelParameters(streamID: UUID(), action: .close))

        XCTAssertTrue(tunnel.isOpen)
        XCTAssertTrue(control.frames.isEmpty)
    }

    // MARK: Sharing the outbound queue

    func testADeferredConversationFrameLetsQueuedTerminalOutputGoNext() async throws {
        let queue = CompanionConnectionWorkQueue(limits: .outbound)
        defer { queue.cancel() }
        var order: [String] = []
        var release: CheckedContinuation<Void, Never>?
        let first = Task {
            try await queue.enqueueWaiting(cost: 10) {
                await withCheckedContinuation { release = $0 }
                order.append("conversation 1")
            }
            // The next conversation frame is only offered once this one has gone.
            try await queue.enqueueWaiting(cost: 10) { order.append("conversation 2") }
        }
        try await waitUntil { release != nil }
        try queue.enqueue(cost: 10) { order.append("terminal") }
        release?.resume()
        try await first.value

        XCTAssertEqual(order, ["conversation 1", "terminal", "conversation 2"])
    }

    func testWaitingLeavesMostOfTheQueueFreeAndNeverOverflows() async throws {
        let queue = CompanionConnectionWorkQueue(limits: .init(maximumItems: 8, maximumBytes: 1_024))
        defer { queue.cancel() }
        var release: CheckedContinuation<Void, Never>?
        var ran = false
        try queue.enqueue(cost: 1) { await withCheckedContinuation { release = $0 } }
        try queue.enqueue(cost: 1) {}
        try queue.enqueue(cost: 1) {}
        let waiting = Task { try await queue.enqueueWaiting(cost: 1) { ran = true } }
        try await waitUntil { release != nil }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(ran)

        release?.resume()
        try await waiting.value

        XCTAssertTrue(ran)
    }

    func testASendCancelledBeforeItsTurnIsNotDelivered() async throws {
        let queue = CompanionConnectionWorkQueue(limits: .outbound)
        defer { queue.cancel() }
        var release: CheckedContinuation<Void, Never>?
        var order: [String] = []
        try queue.enqueue(cost: 1) { await withCheckedContinuation { release = $0 } }
        try await waitUntil { release != nil }
        let replaced = Task { try await queue.enqueueWaiting(cost: 1) { order.append("replaced") } }
        try await waitUntil { queue.hasPendingOperations }

        // Nothing runs between these two, so the queue can get to the send before its caller does.
        replaced.cancel()
        release?.resume()
        _ = await replaced.result
        let next = Task { try await queue.enqueueWaiting(cost: 1) { order.append("next") } }
        try await next.value

        XCTAssertEqual(order, ["next"])
    }

    func testCancellingEndsAWaitOnASaturatedQueue() async throws {
        let queue = CompanionConnectionWorkQueue(limits: .init(maximumItems: 4, maximumBytes: 1_024))
        var release: CheckedContinuation<Void, Never>?
        try queue.enqueue(cost: 1) { await withCheckedContinuation { release = $0 } }
        try queue.enqueue(cost: 1) {}
        let waitingForRoom = Task { try await queue.enqueueWaiting(cost: 1) {} }
        try await waitUntil { release != nil }

        queue.cancel()

        do {
            try await waitingForRoom.value
            XCTFail("Expected the wait to end")
        } catch is CancellationError {}
        release?.resume()
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
