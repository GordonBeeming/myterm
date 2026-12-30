import Foundation
import MyTermCore
import MyTermPlatform
import MyTermRemote
import os

/// One paired Companion's conversation link to this Mac's conversation host. Frames pass through
/// unread apart from the two the Mac has a say in: a hello and a request to create.
@MainActor
final class CompanionConversationTunnel {
    /// What a waiting send hands the peer. A throw means the peer is gone or this work was dropped.
    typealias Deliver = @MainActor (ConversationTunnelParameters) async throws -> Void

    private final class Link {
        let streamID: UUID
        let transport: any ConversationTransport
        var pump: Task<Void, Never>?
        /// Replaced, never reused, when the host connection drops.
        var inbound = CompanionConnectionWorkQueue(limits: .conversation)
        /// Set until the client's hello for the current host connection arrives.
        var awaitingHello = true

        init(streamID: UUID, transport: any ConversationTransport) {
            self.streamID = streamID
            self.transport = transport
        }
    }

    private let connectionID: UUID
    private let makeTransport: @MainActor () -> (any ConversationTransport)?
    private let allowsCreating: @MainActor () -> Bool
    private let deliver: Deliver
    private var link: Link?
    /// The tail of this peer's outgoing conversation messages, so only one is ever outstanding.
    private var outbound: Task<Void, Error>?
    private static let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "conversation-tunnel")

    init(connectionID: UUID, makeTransport: @escaping @MainActor () -> (any ConversationTransport)?,
         allowsCreating: @escaping @MainActor () -> Bool, deliver: @escaping Deliver) {
        self.connectionID = connectionID
        self.makeTransport = makeTransport
        self.allowsCreating = allowsCreating
        self.deliver = deliver
    }

    var isOpen: Bool { link != nil }

    /// Never waits, so the peer's terminal input is not held behind a conversation host.
    func handle(_ parameters: ConversationTunnelParameters) {
        switch parameters.action {
        case .open: open(parameters.streamID)
        case .frame: receive(parameters)
        case .close:
            guard link?.streamID == parameters.streamID else { return }
            log("closed by the peer")
            tearDown()
        case .connected, .disconnected:
            log("ignored a message only this Mac sends")
        }
    }

    /// Drops the host connection at once, whether or not the peer can still be told anything.
    func tearDown() {
        guard let link else { return }
        self.link = nil
        link.pump?.cancel()
        link.inbound.cancel()
        (link.transport as? ConversationSocketTransport)?.close()
    }

    private func open(_ streamID: UUID) {
        tearDown()
        guard let transport = makeTransport() else {
            log("refused: conversations are not available")
            notifyClosed(streamID)
            return
        }
        let link = Link(streamID: streamID, transport: transport)
        self.link = link
        log("opened")
        let events = transport.events
        link.pump = Task { [weak self, weak link] in
            for await event in events {
                guard let self, let link, self.link === link, !Task.isCancelled else { return }
                do {
                    try await self.forward(event, on: link)
                } catch {
                    // The peer is gone or the stream was replaced, so there is nobody to tell.
                    self.log("stopped forwarding: \(error.localizedDescription)")
                    return
                }
            }
            guard let self, let link, self.link === link, !Task.isCancelled else { return }
            self.log("the conversation host link ended")
            self.tearDown()
            self.notifyClosed(link.streamID)
        }
    }

    private func forward(_ event: ConversationTransportEvent, on link: Link) async throws {
        switch event {
        case .connected:
            link.awaitingHello = true
            try await send(ConversationTunnelParameters(streamID: link.streamID, action: .connected))
        case .disconnected:
            // What is queued was meant for the connection that just ended.
            link.inbound.cancel()
            link.inbound = CompanionConnectionWorkQueue(limits: .conversation)
            link.awaitingHello = true
            try await send(ConversationTunnelParameters(streamID: link.streamID, action: .disconnected))
        case .frame(let frame):
            try await send(ConversationTunnelParameters(
                streamID: link.streamID, action: .frame, kind: frame.kind, payload: frame.payload))
        }
    }

    private func receive(_ parameters: ConversationTunnelParameters) {
        guard let link, link.streamID == parameters.streamID, let kind = parameters.kind else { return }
        if link.awaitingHello {
            guard kind == ConversationRequestKind.hello.rawValue else { return }
            link.awaitingHello = false
        }
        let frame = ConversationFrame(kind: kind, payload: parameters.payload)
        do {
            try link.inbound.enqueue(cost: frame.payload.count) { [weak self, weak link] in
                guard let self, let link, self.link === link else { return }
                await self.forwardToHost(frame, on: link)
            }
        } catch {
            log("closed: \(error.localizedDescription)")
            tearDown()
            notifyClosed(parameters.streamID)
        }
    }

    private func forwardToHost(_ frame: ConversationFrame, on link: Link) async {
        do {
            if frame.kind == ConversationRequestKind.create.rawValue, !allowsCreating() {
                try await refuseCreation(frame, on: link)
            } else {
                try await link.transport.send(frame)
            }
        } catch {
            // The client's request times out, or hears of the disconnection that caused this.
            log("could not pass a frame on: \(error.localizedDescription)")
        }
    }

    private func refuseCreation(_ frame: ConversationFrame, on link: Link) async throws {
        struct RequestID: Decodable { let id: String }
        let id = try JSONDecoder().decode(RequestID.self, from: frame.payload).id
        let reply = try ConversationFrameCodec.frame(.error, ConversationErrorReply(
            id: id, code: .disabled, message: "New conversations are turned off on this Mac."))
        try await send(ConversationTunnelParameters(
            streamID: link.streamID, action: .frame, kind: reply.kind, payload: reply.payload))
    }

    private func notifyClosed(_ streamID: UUID) {
        let parameters = ConversationTunnelParameters(streamID: streamID, action: .close)
        Task { [weak self] in
            do { try await self?.send(parameters) }
            catch { self?.log("could not say the stream closed: \(error.localizedDescription)") }
        }
    }

    private func send(_ parameters: ConversationTunnelParameters) async throws {
        let previous = outbound
        let deliver = deliver
        let next = Task {
            // An earlier message that failed or was dropped does not stop later ones.
            _ = await previous?.result
            try Task.checkCancellation()
            try await deliver(parameters)
        }
        outbound = next
        try await withTaskCancellationHandler {
            try await next.value
        } onCancel: {
            next.cancel()
        }
    }

    private func log(_ message: String) {
        let short = String(connectionID.uuidString.prefix(8))
        Self.logger.notice("\(short, privacy: .public): \(message, privacy: .public)")
    }
}
