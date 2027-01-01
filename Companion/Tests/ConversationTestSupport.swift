import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI
import XCTest
import os
@testable import MyTermCompanion

final class ControlledTransport: ConversationTransport, Sendable {
    let events: AsyncStream<ConversationTransportEvent>
    let isRelayed = false
    private let writer: AsyncStream<ConversationTransportEvent>.Continuation

    init() {
        (events, writer) = AsyncStream.makeStream(of: ConversationTransportEvent.self)
    }

    func send(_ frame: ConversationFrame) async throws {}

    func report(_ event: ConversationTransportEvent) { writer.yield(event) }
}

/// A conversation host that answers every request and can be lost.
final class HostLosingStream: RelayServerByteStream, Sendable {
    let incoming: AsyncThrowingStream<Data, Error>
    private let writer: AsyncThrowingStream<Data, Error>.Continuation
    private let count = OSAllocatedUnfairLock(initialState: 0)

    var hellos: Int { count.withLock { $0 } }
    var lists: Int { listCount.withLock { $0 } }
    private let listCount = OSAllocatedUnfairLock(initialState: 0)
    private let listIsTruncated: Bool

    var listFails: Bool {
        get { failing.withLock { $0 } }
        set { failing.withLock { $0 = newValue } }
    }
    private let failing: OSAllocatedUnfairLock<Bool>
    private let folders = OSAllocatedUnfairLock<String?>(initialState: nil)
    var unansweredFolders: String? { folders.withLock { $0 } }
    private let creating = OSAllocatedUnfairLock<String?>(initialState: nil)
    var unansweredCreate: String? { creating.withLock { $0 } }

    func acceptCreate(_ summary: ConversationSummary) throws {
        guard let id = unansweredCreate else { return }
        let json = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        reply(.ok, #"{"id":"\#(id)","result":{"summary":\#(json)}}"#)
    }

    func refuseCreate() {
        guard let id = unansweredCreate else { return }
        reply(.error, #"{"id":"\#(id)","code":"invalid","message":"No room."}"#)
    }

    private let features: [String]
    private let catalogue: ConversationCatalogue?
    private let routeCarriesFeatures: Bool
    private let received = OSAllocatedUnfairLock(initialState: [(kind: UInt8, payload: Data)]())
    private let partsSent = OSAllocatedUnfairLock(initialState: 0)

    var kinds: [UInt8] { received.withLock { $0.map(\.kind) } }
    var answers: [Data] {
        received.withLock { $0.filter { $0.kind == ConversationRequestKind.answer.rawValue }.map(\.payload) }
    }
    var catalogueFrames: Int { partsSent.withLock { $0 } }

    init(listIsTruncated: Bool = false, listFails: Bool = false, features: [String] = [],
         catalogue: ConversationCatalogue? = nil, routeCarriesFeatures: Bool = true) {
        self.routeCarriesFeatures = routeCarriesFeatures
        self.features = features
        self.catalogue = catalogue
        self.listIsTruncated = listIsTruncated
        failing = OSAllocatedUnfairLock(initialState: listFails)
        (incoming, writer) = AsyncThrowingStream.makeStream(of: Data.self)
    }

    func send(_ bytes: Data) async throws {
        struct Request: Decodable { let id: String }
        let id = try JSONDecoder().decode(Request.self, from: bytes.dropFirst(5)).id
        received.withLock { $0.append((bytes.first ?? 0, Data(bytes.dropFirst(5)))) }
        if bytes.first == ConversationRequestKind.catalogue.rawValue, let catalogue {
            let whole = try ConversationFrameCodec.frame(.ok, ConversationOkReply(id: id, result: catalogue))
            let parts = try ConversationFrameCodec.split(whole, key: id)
            partsSent.withLock { $0 = parts.count }
            for part in parts { writer.yield(try ConversationFrameCodec.encode(part)) }
        } else if bytes.first == ConversationRequestKind.hello.rawValue {
            count.withLock { $0 += 1 }
            let listed = String(decoding: try JSONEncoder().encode(features), as: UTF8.self)
            reply(.helloOk, #"{"id":"\#(id)","protocol":1,"agents":[],"features":\#(listed)\#(routeCarriesFeatures ? #","routeFeatures":"# + listed : "")}"#)
        } else if bytes.first == ConversationRequestKind.list.rawValue {
            listCount.withLock { $0 += 1 }
            if listFails {
                reply(.error, #"{"id":"\#(id)","code":"invalid","message":"No list today."}"#)
                return
            }
            reply(.ok, #"{"id":"\#(id)","result":{"conversations":[],"truncated":\#(listIsTruncated)}}"#)
        } else if bytes.first == ConversationRequestKind.options.rawValue {
            reply(.ok, #"{"id":"\#(id)","result":{"agents":[],"profiles":[],"defaults":{"agent":"claude"},"models":[],"reasonings":[]}}"#)
        } else if bytes.first == ConversationRequestKind.create.rawValue {
            creating.withLock { $0 = id }
        } else if bytes.first == ConversationRequestKind.send.rawValue {
            reply(.ok, #"{"id":"\#(id)","result":{"messageId":"m1"}}"#)
        } else if bytes.first == ConversationRequestKind.folders.rawValue {
            folders.withLock { $0 = id }
        } else {
            reply(.ok, #"{"id":"\#(id)","result":{}}"#)
        }
    }

    func loseHost() {
        if let id = unansweredFolders {
            reply(.error, #"{"id":"\#(id)","code":"internal","message":"The conversation service stopped."}"#)
        }
        reply(.error, #"{"id":"","code":"internal","message":"The conversation service stopped."}"#)
    }

    private func reply(_ kind: ConversationReplyKind, _ json: String) {
        let payload = Data(json.utf8)
        var length = UInt32(payload.count).bigEndian
        writer.yield(Data([kind.rawValue]) + withUnsafeBytes(of: &length) { Data($0) } + payload)
    }
}

func waitingSummary(id: String, waitingFor: ConversationWaitingFor) -> ConversationSummary {
    ConversationSummary(
        id: id, title: "Waiting", agent: .scripted, permissions: .ask, baseFolder: "/tmp/a",
        folder: "/tmp/a", state: ConversationState(kind: .waiting, waitingFor: waitingFor),
        updatedAt: "2026-12-28T00:00:00Z", archived: false)
}
