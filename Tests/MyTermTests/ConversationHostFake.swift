import Foundation
import MyTermCore
import MyTermPlatform
@testable import MyTerm

/// A conversation host whose answers a test chooses. It serves one conversation, can leave it out
/// of its list as a host with too many does, and can hold its replies back.
actor FakeConversationHost: ConversationTransport {
    nonisolated let isRelayed = false
    nonisolated let events: AsyncStream<ConversationTransportEvent>
    private nonisolated let continuation: AsyncStream<ConversationTransportEvent>.Continuation
    private let control: FakeConversationHostControl
    private(set) var received: [ConversationFrame] = []

    init(_ control: FakeConversationHostControl) {
        self.control = control
        (events, continuation) = AsyncStream.makeStream(of: ConversationTransportEvent.self)
        if !control.isSilent { continuation.yield(.connected) }
    }

    nonisolated func drop() {
        continuation.yield(.disconnected)
    }

    nonisolated func reconnect() {
        continuation.yield(.connected)
    }

    nonisolated func emit(_ frame: ConversationFrame) {
        continuation.yield(.frame(frame))
    }

    func send(_ frame: ConversationFrame) async throws {
        try Task.checkCancellation()
        received.append(frame)
        control.record(frame)
        struct Request: Decodable { let id: String; let conversation: String? }
        let request = try JSONDecoder().decode(Request.self, from: frame.payload)
        guard let kind = ConversationRequestKind(rawValue: frame.kind), !control.isSilent else { return }
        switch kind {
        case .hello:
            try reply(.helloOk, ConversationHelloReply(
                id: request.id, protocol: ConversationProtocol.version,
                agents: [ConversationAgentInfo(agent: .scripted, available: true)], features: []))
        case .list:
            await control.waitForRelease()
            try reply(.ok, ConversationOkReply(id: request.id, result: ConversationListResult(
                conversations: control.listed, truncated: true)))
        case .subscribe:
            guard let summary = control.transcript, summary.id == request.conversation else {
                try reply(.error, ConversationErrorReply(
                    id: request.id, code: .notFound, message: "There is no such conversation."))
                return
            }
            try reply(.ok, ConversationOkReply(id: request.id, result: ConversationPage(
                events: [ConversationSequencedEvent(seq: 1, event: .created(summary))], head: 1, live: true)))
        case .send where control.leavesSendsUnanswered:
            return
        case .create:
            guard let summary = control.transcript else { return }
            try reply(.ok, ConversationOkReply(id: request.id, result: ConversationCreateResult(summary: summary)))
        default:
            try reply(.ok, ConversationOkReply(id: request.id, result: ConversationEmptyResult()))
        }
    }

    private nonisolated func reply(_ kind: ConversationReplyKind, _ value: some Encodable) throws {
        continuation.yield(.frame(try ConversationFrameCodec.frame(kind, value)))
    }
}

/// What every host connection a test server opens shares.
final class FakeConversationHostControl: @unchecked Sendable {
    private let lock = NSLock()
    private var _listed: [ConversationSummary] = []
    private var _transcript: ConversationSummary?
    private var _isSilent = false
    private var _leavesSendsUnanswered = false
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var _frames: [ConversationFrame] = []

    var listed: [ConversationSummary] {
        get { lock.withLock { _listed } }
        set { lock.withLock { _listed = newValue } }
    }
    var transcript: ConversationSummary? {
        get { lock.withLock { _transcript } }
        set { lock.withLock { _transcript = newValue } }
    }
    var isSilent: Bool {
        get { lock.withLock { _isSilent } }
        set { lock.withLock { _isSilent = newValue } }
    }
    var leavesSendsUnanswered: Bool {
        get { lock.withLock { _leavesSendsUnanswered } }
        set { lock.withLock { _leavesSendsUnanswered = newValue } }
    }
    var frames: [ConversationFrame] { lock.withLock { _frames } }

    func record(_ frame: ConversationFrame) { lock.withLock { _frames.append(frame) } }

    /// Lists are answered only after `release`.
    func hold() { lock.withLock { held = true } }

    func release() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            held = false
            defer { waiters = [] }
            return waiters
        }
        for waiter in waiting { waiter.resume() }
    }

    func waitForRelease() async {
        await withCheckedContinuation { continuation in
            let resumesNow = lock.withLock {
                guard held else { return true }
                waiters.append(continuation)
                return false
            }
            if resumesNow { continuation.resume() }
        }
    }
}

final class FakeHostServer: ConversationServer, @unchecked Sendable {
    let files: ConversationServerFiles
    private let make: @Sendable () -> any ConversationTransport
    private let lock = NSLock()
    private var _made: [any ConversationTransport] = []

    init(directory: URL, make: @escaping @Sendable () -> any ConversationTransport) {
        files = ConversationServerFiles(directory: directory)
        self.make = make
    }

    var made: [any ConversationTransport] { lock.withLock { _made } }

    func ensureRunning() async throws {}

    func makeTransport() -> any ConversationTransport {
        let transport = make()
        lock.withLock { _made.append(transport) }
        return transport
    }
}

func fakeSummary(_ id: String, folder: String = "/tmp/project") -> ConversationSummary {
    ConversationSummary(id: id, title: "Title \(id)", agent: .codex, baseFolder: folder, folder: folder,
                        updatedAt: "2026-01-01T00:00:00Z")
}
