#if os(macOS)
import CryptoKit
import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSL
import os
import Testing
import X509
@testable import MyTermRemote

private func tunnelEnding(_ payload: Data) -> Data {
    Data(#"{"stream":\#(payload.prefix(4).reduce(0) { $0 << 8 | Int($1) })}"#.utf8)
}

/// Lists and attaches one session.
private func terminalServer(_ session: UUID) -> FakeLaneServer {
    FakeLaneServer(handle: { kind, payload in
        switch kind {
        case 20: [(0x8a, Data([2]) + NativeTerminalWire.uuidBytes(session))]
        case 18:
            [(0x81, Data([0, 0, 0, 2, 0, 0, 0, 3, 1])),
             (0x84, Data(count: 25)),
             (0x86, Data([0, 0, 0, 0, 0, 0, 0, 40, 0, 0, 0, 1])),
             (0x87, Data([42]))]
        default: []
        }
    })
}

/// Answers the account capability, refusing with each of `refusals` first.
private func capable(refusingWith refusals: [String], then pushed: [(UInt8, Data)] = []) -> FakeLaneServer {
    let left = OSAllocatedUnfairLock(initialState: refusals)
    return FakeLaneServer(handle: { kind, payload in
        guard kind == 16 else { return [] }
        if let reason = left.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) {
            return [(0x83, Data(reason.utf8))]
        }
        return [(0x89, payload)] + pushed
    })
}

private func serverClient(_ server: FakeLaneServer, _ shared: AccountRelayConnection) throws -> AccountServerClient {
    try AccountServerClient(connection: shared, server: server.record, endpointKey: CloudflareRelayEndpointKey())
}

/// One web view laneConnection through the proxy, held open after its first echoServer until `held` returns.
private func browse(_ endpoint: RemoteBrowserProxyEndpoint, _ text: String,
                    held: @escaping @Sendable () async -> Void) async throws {
    let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .connect(host: "127.0.0.1", port: Int(endpoint.port)) { channel in
            channel.eventLoop.makeCompletedFuture {
                try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
            }
        }
    let credentials = Data("\(endpoint.username):\(endpoint.password)".utf8).base64EncodedString()
    try await channel.executeThenClose { inbound, outbound in
        var reader = inbound.makeAsyncIterator()
        var received = ""
        func read(until suffix: String) async throws {
            while !received.hasSuffix(suffix) {
                let buffer = try #require(try await reader.next())
                received += String(decoding: buffer.readableBytesView, as: UTF8.self)
            }
        }
        try await outbound.write(ByteBuffer(string:
            "CONNECT localhost:80 HTTP/1.1\r\nProxy-Authorization: Basic \(credentials)\r\n\r\n"))
        try await read(until: "\r\n\r\n")
        try await outbound.write(ByteBuffer(string: text))
        try await read(until: "echoServer:\(text)")
        await held()
    }
}

/// Takes uploads, remembering the most that were in progress at once.
private final class FakeUploads: Sendable {
    struct Piece: Decodable {
        let upload, data, kind: String
        let name, conversation, session: String?
        let index, total, offset: Int
        let last: Bool
    }
    struct State {
        var held: [String: Data] = [:]
        var finished: [String: Data] = [:]
        var names: [String] = []
        var started = 0
        var most = 0
        /// Answers kept back until a window's worth of parts has arrived.
        var owed: [(UInt8, Data)] = []
        var flushes = 0
        var kept: [String: String] = [:]
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    /// With a window, nothing after the first part is answered until that many have arrived, so a
    /// client that waits for each answer never finishes.
    func server(delay: TimeInterval = 0, window: Int? = nil, refusingAt refused: Int? = nil,
                losingLastAnswer lost: (@Sendable () -> Void)? = nil) -> FakeLaneServer {
        FakeLaneServer(handle: { [state] kind, payload in
            guard kind == 58, let piece = try? JSONDecoder().decode(Piece.self, from: payload),
                  let bytes = Data(base64URL: piece.data) else { return [(0x83, Data("bad".utf8))] }
            Thread.sleep(forTimeInterval: delay)
            return state.withLock { state -> [(UInt8, Data)] in
                func answer(_ text: String) -> (UInt8, Data) { (0xa7, Data(text.utf8)) }
                if piece.index == 0 {
                    if let path = state.kept[piece.upload] { return [answer(#"{"path":"\#(path)"}"#)] }
                    state.started += 1
                    state.held[piece.upload] = nil
                    state.owed = []
                }
                if piece.index == refused { return [answer(#"{"error":"No room."}"#)] }
                var held = state.held[piece.upload] ?? Data()
                guard piece.offset == held.count else { return [answer(#"{"error":"out of order"}"#)] }
                held.append(bytes)
                state.held[piece.upload] = held
                state.most = max(state.most, state.held.count)
                let offered = window.map { #","window":\#($0)"# } ?? ""
                if !piece.last {
                    let received = answer(#"{"received":\#(held.count)\#(offered)}"#)
                    guard let window, piece.index > 0 else { return [received] }
                    state.owed.append(received)
                    guard state.owed.count == window else { return [] }
                    state.flushes += 1
                    defer { state.owed = [] }
                    return state.owed
                }
                state.held[piece.upload] = nil
                state.finished[piece.name ?? ""] = held
                state.names.append("\(piece.kind) \(piece.conversation ?? "-")")
                let path = "/uploads/\(piece.name ?? "")"
                state.kept[piece.upload] = path
                defer { state.owed = [] }
                if let lost, state.started == 1 {
                    lost()
                    return []
                }
                return state.owed + [answer(#"{"path":"\#(path)"}"#)]
            }
        })
    }
}

private func temporaryFile(_ contents: Data) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try contents.write(to: url)
    return url
}

/// Long enough for what follows a numbered frame to pile up behind it, as a far link has it.
private let farLink: @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(5)) }

struct AccountRelayLaneOfflineTests {
    @Test(.timeLimit(.minutes(1)))
    func aDroppedSocketEndsLanesAndReconnects() async throws {
        let one = echoServer("one:")
        let relay = FakeLaneRelay([one], slowLink: farLink)
        let shared = laneConnection(relay)
        let lane = try await shared.openLane(to: one.record)
        await relay.drop()
        var iterator = lane.incoming.makeAsyncIterator()
        do { while try await iterator.next() != nil {} } catch {}
        let next = AccountFrames(try await shared.openLane(to: one.record))
        #expect(try await roundTrip(next, "again") == "one:again")
        #expect(await relay.connects == 2)
        await shared.close()
        await #expect(throws: RemoteError.offline) { _ = try await shared.openLane(to: one.record) }
    }

    @Test(.timeLimit(.minutes(1)))
    func theServerClientSpeaksTheAccountMessages() async throws {
        let id = UUID()
        let server = FakeLaneServer(handle: { kind, payload in
            switch kind {
            case 16: [(0x89, payload)]
            case 50 where payload.isEmpty:
                [(0xa0, Data(#"{"sessions":[{"id":"\#(id.uuidString)","running":true,"agentState":"working"}],"more":true}"#.utf8))]
            case 50: [(0xa0, Data(#"{"sessions":[],"more":false}"#.utf8))]
            case 51: [(0xa1, Data("{}".utf8))]
            case 54: [(0xa3, tunnelNumber(payload))]
            case 55: [(0xa4, payload), (0xa5, tunnelEnding(payload))]
            case 57: [(0xa6, Data(#"{"error":"No such file."}"#.utf8))]
            case 11: [(0x83, Data("Too many terminals.".utf8))]
            default: []
            }
        })
        let relay = FakeLaneRelay([server], slowLink: farLink)
        let shared = laneConnection(relay)
        let client = try AccountServerClient(connection: shared, server: server.record,
                                             endpointKey: CloudflareRelayEndpointKey())
        #expect(try await client.isSupported())
        let sessions = try await client.sessions()
        #expect(sessions.map(\.id) == [id.uuidString])
        #expect(sessions.first?.agentState == .working)
        #expect(try await client.layoutKey() == nil)
        let tunnel = try await client.openTunnel(host: "localhost", port: 80)
        try await tunnel.send(Data("GET".utf8))
        var received = Data()
        for try await bytes in tunnel.incoming { received.append(bytes) }
        #expect(received == Data("GET".utf8))
        await tunnel.close()
        await #expect(throws: AccountError.refused("No such file.")) {
            _ = try await client.readFile(path: "/x", offset: 0, length: 10)
        }
        await #expect(throws: AccountError.refused("Too many terminals.")) {
            _ = try await client.launch(AccountLaunchRequest())
        }
        await shared.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func aTerminalReattachesAfterTheSocketDrops() async throws {
        let session = UUID()
        let server = terminalServer(session)
        let relay = FakeLaneRelay([server], slowLink: farLink)
        let shared = laneConnection(relay)
        let client = try AccountServerClient(connection: shared, server: server.record,
                                             endpointKey: CloudflareRelayEndpointKey())
        let terminal = client.terminal(session: session)
        var events = terminal.events.makeAsyncIterator()
        guard case .attached(let first) = await events.next() else {
            Issue.record("Expected an attachment")
            return
        }
        #expect(first.checkpoint == Data([42]))
        await relay.drop()
        guard case .reconnecting = await events.next() else {
            Issue.record("Expected to be reconnecting")
            return
        }
        var attached = false
        while !attached, let event = await events.next() {
            if case .attached = event { attached = true }
        }
        #expect(attached)
        await terminal.close()
        #expect(await events.next() == nil)
        await shared.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func stoppingASessionSendsTheControlThisDeviceHolds() async throws {
        let session = UUID()
        let deviceKey = CloudflareRelayEndpointKey()
        let device = try CloudflareCompanionTransport.connectionID(for: deviceKey.endpointID)
        let held = NativeTerminalWire.expectedController(.init(owner: device, revision: 7, ownerConnected: false))
        let stopped = OSAllocatedUnfairLock(initialState: Data())
        let server = FakeLaneServer(handle: { kind, payload in
            switch kind {
            case 15: return [(0x84, held + Data([0]))]
            case 14:
                stopped.withLock { $0 = payload }
                return [(0x83, Data("Terminal session stopped".utf8))]
            default: return []
            }
        })
        let shared = laneConnection(FakeLaneRelay([server], slowLink: farLink))
        let client = try AccountServerClient(connection: shared, server: server.record, endpointKey: deviceKey)
        try await client.stop(session: session)
        #expect(stopped.withLock { $0 }
            == NativeTerminalWire.uuidBytes(session) + NativeTerminalWire.uuidBytes(device) + held)
        await shared.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func aServerTooOldForSavedTextStillStartsTheShell() async throws {
        let asked = OSAllocatedUnfairLock(initialState: [Bool]())
        let server = FakeLaneServer(handle: { kind, payload in
            switch kind {
            case 11:
                let withHistory = payload.range(of: Data("\"history\"".utf8)) != nil
                asked.withLock { $0.append(withHistory) }
                return withHistory ? [(UInt8(0x83), Data("Invalid terminal launch settings".utf8))]
                    : [(UInt8(0x81), Data()), (UInt8(0x84), Data())]
            case 10: return [(0x83, Data())]
            default: return []
            }
        })
        let shared = laneConnection(FakeLaneRelay([server], slowLink: farLink))
        let client = try AccountServerClient(connection: shared, server: server.record,
                                             endpointKey: CloudflareRelayEndpointKey())
        _ = try await client.launch(AccountLaunchRequest(history: "make: done"))
        #expect(asked.withLock { $0 } == [true, false])
        await shared.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func anEarlierLayoutKeyIsFoundAmongThoseTheServerKept() async throws {
        let old = try AccountLayoutKey(generation: 1, key: Data(repeating: 1, count: 32))
        let new = try AccountLayoutKey(generation: 2, key: Data(repeating: 2, count: 32))
        let reply = Data(#"{"generation":2,"key":"\#(new.key.base64URL)","previous":[{"generation":1,"key":"\#(old.key.base64URL)"}]}"#.utf8)
        let server = FakeLaneServer(handle: { kind, _ in kind == 51 ? [(UInt8(0xa1), reply)] : [] })
        let shared = laneConnection(FakeLaneRelay([server], slowLink: farLink))
        let client = try AccountServerClient(connection: shared, server: server.record,
                                             endpointKey: CloudflareRelayEndpointKey())
        #expect(try await client.layoutKey() == new)
        #expect(try await client.layoutKey(generation: 1) == old)
        #expect(try await client.layoutKey(generation: 3) == nil)
        await shared.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func onlyTheOldServersRefusalMeansUnsupported() async throws {
        let old = capable(refusingWith: ["Incompatible terminal replay capability"])
        let oldRelay = FakeLaneRelay([old], slowLink: farLink)
        #expect(try await serverClient(old, laneConnection(oldRelay)).isSupported() == false)

        let reasons = ["Local terminal laneConnection limit reached",
                       "An earlier terminal session owner is still running and cannot be reached"]
        let busy = capable(refusingWith: reasons)
        let relay = FakeLaneRelay([busy], slowLink: farLink)
        let client = try serverClient(busy, laneConnection(relay))
        for reason in reasons {
            await #expect(throws: AccountError.refused(reason)) { _ = try await client.isSupported() }
        }
        #expect(try await client.isSupported())
    }

    @Test(.timeLimit(.minutes(1)))
    func watchingForChangesOutlastsATemporaryRefusal() async throws {
        var revision = UInt64(7).bigEndian
        let announced = withUnsafeBytes(of: &revision) { Data($0) }
        let server = capable(refusingWith: ["Local terminal laneConnection limit reached"], then: [(0xa2, announced)])
        let relay = FakeLaneRelay([server], slowLink: farLink)
        var changes = try serverClient(server, laneConnection(relay)).layoutChanges().makeAsyncIterator()
        #expect(await changes.next() == 7)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRequestTheServerHadNoRoomForIsAskedAgain() async throws {
        let full = "This server has too many connections open. Close one and try again."
        let server = capable(refusingWith: [full, full])
        let relay = FakeLaneRelay([server], slowLink: farLink)
        #expect(try await serverClient(server, laneConnection(relay)).isSupported())
    }

    @Test(.timeLimit(.minutes(1)))
    func aHandshakeNeverAnsweredTimesOutAndGivesTheLaneBack() async throws {
        let one = echoServer("one:")
        let relay = FakeLaneRelay([one], slowLink: farLink)
        let shared = laneConnection(relay, readyTimeout: .seconds(1))
        await relay.setSilent(true)
        await #expect(throws: RemoteError.timedOut) { _ = try await shared.openLane(to: one.record) }
        await relay.setSilent(false)
        var open: [RelayLane] = []
        for _ in 0..<12 { open.append(try await shared.openLane(to: one.record, use: .session, slotWait: .zero)) }
        for lane in open { await lane.close() }
    }

    @Test(.timeLimit(.minutes(1)))
    func openLanesLeaveRoomForRequestsAndAFullServerIsWaitedFor() async throws {
        let one = echoServer("one:")
        let relay = FakeLaneRelay([one], slowLink: farLink)
        let shared = laneConnection(relay)
        var open: [RelayLane] = []
        for _ in 0..<12 {
            open.append(try await shared.openLane(to: one.record, use: .session, slotWait: .zero))
        }
        await #expect(throws: AccountError.tooManyConnections) {
            _ = try await shared.openLane(to: one.record, use: .session, slotWait: .milliseconds(50))
        }
        var requests: [RelayLane] = []
        for _ in 0..<4 {
            requests.append(try await shared.openLane(to: one.record, use: .request, slotWait: .zero))
        }
        await #expect(throws: AccountError.tooManyConnections) {
            _ = try await shared.openLane(to: one.record, use: .request, slotWait: .zero)
        }
        let waiting = Task { try await shared.openLane(to: one.record, use: .request, slotWait: .seconds(30)) }
        let abandoned = Task { try await shared.openLane(to: one.record, use: .request, slotWait: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(100))
        abandoned.cancel()
        await #expect(throws: CancellationError.self) { _ = try await abandoned.value }
        await requests.removeLast().close()
        let admitted = AccountFrames(try await waiting.value)
        #expect(try await roundTrip(admitted, "in") == "one:in")
        for lane in open + requests { await lane.close() }
    }

    @Test(.timeLimit(.minutes(1)))
    func aTerminalWithNoRoomSaysSoAndAttachesWhenThereIs() async throws {
        let session = UUID()
        let server = terminalServer(session)
        let relay = FakeLaneRelay([server], slowLink: farLink)
        let shared = laneConnection(relay)
        var open: [RelayLane] = []
        for _ in 0..<12 {
            open.append(try await shared.openLane(to: server.record, use: .session, slotWait: .zero))
        }
        let terminal = try serverClient(server, shared).terminal(session: session)
        var events = terminal.events.makeAsyncIterator()
        guard case .reconnecting(let reason) = await events.next() else {
            Issue.record("Expected a reason")
            return
        }
        #expect(reason == "This server has too many connections open. Close one and try again.")
        let freed = open.removeLast()
        let later = Task {
            try await Task.sleep(for: .milliseconds(200))
            await freed.close()
        }
        guard case .attached = await events.next() else {
            Issue.record("Expected an attachment")
            return
        }
        try await later.value
        await terminal.close()
        for lane in open { await lane.close() }
    }

    @Test(.timeLimit(.minutes(1)))
    func anImageGoesInPiecesEachWithItsOwnDeadline() async throws {
        struct Piece: Decodable {
            let session, upload, data: String
            let index, total, offset: Int
            let last: Bool
        }
        let image = Data((0..<60_000).map { (index: Int) -> UInt8 in UInt8(truncatingIfNeeded: index &* 31) })
        let session = UUID()
        let received = OSAllocatedUnfairLock(initialState: Data())
        let server = FakeLaneServer(handle: { kind, payload in
            guard kind == 58, let piece = try? JSONDecoder().decode(Piece.self, from: payload),
                  let bytes = Data(base64URL: piece.data) else { return [(0x83, Data("bad".utf8))] }
            // Slow enough that three pieces together outlast one deadline.
            Thread.sleep(forTimeInterval: 0.6)
            let count = received.withLock { held -> Int in
                guard piece.offset == held.count, piece.total == 60_000, bytes.count <= 24_000,
                      piece.session == session.uuidString.lowercased() else { return -1 }
                held.append(bytes)
                return held.count
            }
            let reply = piece.last ? #"{"path":"/tmp/images/a.png"}"# : #"{"received":\#(count)}"#
            return [(0xa7, Data(reply.utf8))]
        })
        let relay = FakeLaneRelay([server], slowLink: farLink)
        let shared = laneConnection(relay)
        let record = server.record
        let client = AccountServerClient(clientID: UUID(), timeout: .milliseconds(1_500)) {
            try await shared.openLane(to: record)
        }
        #expect(try await client.uploadImage(image, session: session) == "/tmp/images/a.png")
        #expect(received.withLock { $0 } == image)
        await #expect(throws: RemoteError.messageTooLarge) {
            _ = try await client.uploadImage(Data(), session: session)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func anImageForAConversationNamesNoSession() async throws {
        let asked = OSAllocatedUnfairLock(initialState: Data())
        let server = FakeLaneServer(handle: { _, payload in
            asked.withLock { $0 = payload }
            return [(UInt8(0xa7), Data(#"{"path":"/tmp/images/b.png"}"#.utf8))]
        })
        let relay = FakeLaneRelay([server], slowLink: farLink)
        let client = try serverClient(server, laneConnection(relay))
        #expect(try await client.uploadImage(Data([1, 2, 3])) == "/tmp/images/b.png")
        let sent = try JSONDecoder().decode([String: AccountLayoutValue].self, from: asked.withLock { $0 })
        #expect(sent["session"] == nil && sent["upload"] != nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRefusedImageSaysWhy() async throws {
        let server = FakeLaneServer(handle: { _, _ in [(UInt8(0xa7), Data(#"{"error":"That is not an image."}"#.utf8))] })
        let relay = FakeLaneRelay([server], slowLink: farLink)
        let client = try serverClient(server, laneConnection(relay))
        await #expect(throws: AccountError.refused("That is not an image.")) {
            _ = try await client.uploadImage(Data([1, 2, 3]), session: UUID())
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func closingALaneTellsTheServerSoItFreesItAtOnce() async throws {
        let one = echoServer("one:")
        let relay = FakeLaneRelay([one], slowLink: farLink)
        let shared = laneConnection(relay)
        let lane = try await shared.openLane(to: one.record)
        let frames = AccountFrames(lane)
        #expect(try await roundTrip(frames, "hello") == "one:hello")
        #expect(await relay.closedByClient == 0)
        await lane.close()
        #expect(await relay.closedByClient == 1)
        await shared.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func manyBrowserConnectionsShareOneLaneAndQuietOnesStayOpen() async throws {
        let numbers = OSAllocatedUnfairLock(initialState: (opened: Set<Data>(), ended: 0))
        let server = FakeLaneServer(handle: { kind, payload in
            switch kind {
            case 54:
                let number = tunnelNumber(payload)
                numbers.withLock { _ = $0.opened.insert(number) }
                return [(0xa3, number)]
            case 55: return [(0xa4, echoed(payload))]
            case 56:
                numbers.withLock { $0.ended += 1 }
                return []
            default: return []
            }
        })
        let shared = laneConnection(FakeLaneRelay([server], slowLink: farLink))
        // Two proxies, as with two browser panes of one server.
        let first = AccountBrowserTunnel(server: try serverClient(server, shared))
        let second = AccountBrowserTunnel(server: try serverClient(server, shared))
        let endpoints = [try await first.start(), try await second.start()]
        let (release, finish) = AsyncStream<Void>.makeStream()
        let (served, count) = AsyncStream<Void>.makeStream()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask {
                    try await browse(endpoints[index % 2], "n\(index)") {
                        count.yield()
                        var released = release.makeAsyncIterator()
                        _ = await released.next()
                    }
                }
            }
            var answered = served.makeAsyncIterator()
            for _ in 0..<40 { _ = await answered.next() }
            #expect(numbers.withLock { $0.opened.count } == 40)
            #expect(numbers.withLock { $0.ended } == 0)
            // The tunnels hold one lane, so the other eleven for things that stay open are free.
            var others: [RelayLane] = []
            for _ in 0..<11 {
                others.append(try await shared.openLane(to: server.record, use: .session, slotWait: .seconds(2)))
            }
            for lane in others { await lane.close() }
            group.cancelAll()
            finish.finish()
            do { try await group.waitForAll() } catch is CancellationError {}
        }
        await first.stop()
        await second.stop()
        await shared.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func severalFilesUploadFromDiskTwoAtATime() async throws {
        let uploads = FakeUploads()
        let server = uploads.server(delay: 0.02)
        let client = try serverClient(server, laneConnection(FakeLaneRelay([server], slowLink: farLink)))
        let contents = (0..<5).map { file in Data(repeating: UInt8(file + 1), count: 60_000 + file) }
        let urls = try contents.map(temporaryFile)
        defer { for url in urls { try? FileManager.default.removeItem(at: url) } }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask {
                    let sent = OSAllocatedUnfairLock(initialState: [Int64]())
                    let path = try await client.uploadFile(url, name: "f\(index)", conversation: "c1") { done, total in
                        sent.withLock { $0.append(done) }
                        #expect(total == Int64(60_000 + index))
                    }
                    #expect(path == "/uploads/f\(index)")
                    #expect(sent.withLock { $0 } == [0, 24_000, 48_000, Int64(60_000 + index)])
                }
            }
            try await group.waitForAll()
        }
        let state = uploads.state.withLock { $0 }
        #expect(state.most == 2)
        #expect((0..<5).allSatisfy { state.finished["f\($0)"] == contents[$0] })
        #expect(state.names == Array(repeating: "file c1", count: 5))
    }

    @Test(.timeLimit(.minutes(1)))
    func aServerThatTakesSeveralPartsIsSentThemAheadOfItsAnswers() async throws {
        let uploads = FakeUploads()
        let server = uploads.server(window: 8)
        let relay = FakeLaneRelay([server], slowLink: farLink)
        let client = try serverClient(server, laneConnection(relay))
        let contents = Data((0..<(24_000 * 30 + 5)).map { (index: Int) -> UInt8 in UInt8(truncatingIfNeeded: index) })
        let url = try temporaryFile(contents)
        defer { try? FileManager.default.removeItem(at: url) }
        let sent = OSAllocatedUnfairLock(initialState: [Int64]())
        let path = try await client.uploadFile(url, name: "ahead") { done, _ in sent.withLock { $0.append(done) } }
        #expect(path == "/uploads/ahead")
        #expect(uploads.state.withLock { $0.finished["ahead"] } == contents)
        #expect(uploads.state.withLock { $0.flushes } == 3)
        // One report for the start and one for each part answered, in order.
        #expect(sent.withLock { $0 } == (0...30).map { Int64($0 * 24_000) } + [Int64(contents.count)])
        #expect(await relay.numbered > 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func aRefusalPartWayEndsAnUploadSentAhead() async throws {
        let uploads = FakeUploads()
        let server = uploads.server(window: 8, refusingAt: 12)
        let client = try serverClient(server, laneConnection(FakeLaneRelay([server], slowLink: farLink)))
        let url = try temporaryFile(Data(count: 24_000 * 30))
        defer { try? FileManager.default.removeItem(at: url) }
        await #expect(throws: AccountError.refused("No room.")) {
            _ = try await client.uploadFile(url, name: "refused")
        }
        #expect(uploads.state.withLock { $0.finished.isEmpty })
        #expect(uploads.state.withLock { $0.started } == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingAnUploadSentAheadStopsIt() async throws {
        let uploads = FakeUploads()
        let server = uploads.server(window: 8)
        let client = try serverClient(server, laneConnection(FakeLaneRelay([server], slowLink: farLink)))
        let url = try temporaryFile(Data(count: 24_000 * 200))
        defer { try? FileManager.default.removeItem(at: url) }
        let (started, start) = AsyncStream<Void>.makeStream()
        let upload = Task {
            try await client.uploadFile(url, name: "cancelled") { done, _ in
                if done > 0 { start.yield() }
            }
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        upload.cancel()
        await #expect(throws: CancellationError.self) { _ = try await upload.value }
        #expect(uploads.state.withLock { $0.finished.isEmpty })
    }

    @Test(.timeLimit(.minutes(1)))
    func anUploadWhoseLastAnswerWasLostIsNotSentTwice() async throws {
        let uploads = FakeUploads()
        let (lost, lose) = AsyncStream<Void>.makeStream()
        let server = uploads.server(window: 4, losingLastAnswer: { lose.yield() })
        let relay = FakeLaneRelay([server], slowLink: farLink)
        let client = try serverClient(server, laneConnection(relay))
        let contents = Data(repeating: 7, count: 24_000 * 10)
        let url = try temporaryFile(contents)
        defer { try? FileManager.default.removeItem(at: url) }
        let drop = Task {
            var iterator = lost.makeAsyncIterator()
            _ = await iterator.next()
            await relay.drop()
        }
        defer { drop.cancel() }
        #expect(try await client.uploadFile(url, name: "once") == "/uploads/once")
        #expect(uploads.state.withLock { $0.started } == 1)
        #expect(uploads.state.withLock { $0.names.count } == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func aDroppedUploadIsSentAgainFromTheStart() async throws {
        let uploads = FakeUploads()
        let server = uploads.server(delay: 0.05)
        let relay = FakeLaneRelay([server], slowLink: farLink)
        let client = try serverClient(server, laneConnection(relay))
        let contents = Data((0..<240_000).map { (index: Int) -> UInt8 in UInt8(truncatingIfNeeded: index) })
        let url = try temporaryFile(contents)
        defer { try? FileManager.default.removeItem(at: url) }
        let sent = OSAllocatedUnfairLock(initialState: (progress: [Int64](), dropped: false))
        let path = try await client.uploadFile(url, name: "big") { done, _ in
            let drop = sent.withLock { state in
                state.progress.append(done)
                guard done > 0, !state.dropped else { return false }
                state.dropped = true
                return true
            }
            if drop { Task { await relay.drop() } }
        }
        #expect(path == "/uploads/big")
        #expect(uploads.state.withLock { $0.finished["big"] } == contents)
        #expect(uploads.state.withLock { $0.started } == 2)
        #expect(sent.withLock { $0.progress.filter { $0 == 0 }.count } == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func aLaneTheServerNoLongerKnowsIsClosedByItsNextHeartbeat() async throws {
        let one = echoServer("one:")
        let relay = FakeLaneRelay([one], slowLink: farLink)
        let shared = laneConnection(relay)
        let lane = try await shared.openLane(to: one.record)
        #expect(try await roundTrip(AccountFrames(lane), "hello") == "one:hello")
        await relay.forgetLanes()
        var states = lane.states.makeAsyncIterator()
        #expect(await states.next() == .open)
        guard case .closed = await states.next() else {
            Issue.record("Expected the lane to close")
            return
        }
        await shared.close()
    }

    /// What a slow link feels most: a full TLS record and the few bytes it adds must not leave as one
    /// full frame and one nearly empty one, which halved what every round trip carried.
    @Test(.timeLimit(.minutes(1)))
    func aPipelinedLaneSendsAPileInFullFrames() async throws {
        let (arrivals, arrived) = AsyncStream<Int>.makeStream()
        let server = FakeLaneServer(handle: { kind, payload in
            if kind == 58 { arrived.yield(payload.count) }
            return []
        })
        let relay = FakeLaneRelay([server], slowLink: farLink)
        let shared = laneConnection(relay)
        let lane = try await shared.openLane(to: server.record)
        lane.pipeline()
        // Records of the largest size, as an upload's parts make them, queued faster than they leave.
        let bytes = try NativeTerminalWire.frame(58, payload: Data(count: 32_000))
        for _ in 0..<40 { try await lane.send(bytes) }
        // Closing waits only so long for what is queued, which a slow computer can outlast.
        var whole = 0
        for await size in arrivals.prefix(40) where size == 32_000 { whole += 1 }
        #expect(whole == 40)
        await lane.close()
        let sizes = await relay.numberedSizes
        // On average, since a busy computer can let the sender catch up with TLS and take a part frame.
        // Cut as TLS hands it over, frames average half of this.
        let average = sizes.reduce(0, +) / max(sizes.count, 1)
        #expect(sizes.count > 60 && average > RelayTerminalTLS.maximumRecord * 4 / 5, "\(average): \(sizes)")
        await shared.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func aFileReplacedByOneOfTheSameSizeStopsTheRead() async throws {
        let server = FakeLaneServer(handle: { _, payload in
            struct Query: Decodable { let offset: Int }
            guard let offset = (try? JSONDecoder().decode(Query.self, from: payload))?.offset else { return [] }
            let data = Data(repeating: 7, count: 32_768).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            let version = offset == 0 ? "first" : "second"
            let reply = #"{"size":65536,"offset":\#(offset),"version":"\#(version)","data":"\#(data)"}"#
            return [(0xa6, Data(reply.utf8))]
        })
        var parts = try serverClient(server, laneConnection(FakeLaneRelay([server], slowLink: farLink))).fileContents(path: "/x").makeAsyncIterator()
        #expect(try await parts.next()?.version == "first")
        await #expect(throws: AccountError.fileChanged) { _ = try await parts.next() }
    }
}
#endif
