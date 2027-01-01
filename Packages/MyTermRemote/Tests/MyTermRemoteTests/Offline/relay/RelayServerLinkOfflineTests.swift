import Foundation
import os
import Testing
@testable import MyTermRemote

private func eventually(_ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while try await !condition() {
        try #require(ContinuousClock.now < deadline, "condition not met in time")
        try await Task.sleep(for: .milliseconds(5))
    }
}

struct RelayServerLinkOfflineTests {
    @Test
    func aLostConnectionIsReportedAndConversationsReconnect() async throws {
        let server = FakeLinkServer()
        let link = RelayServerLink(open: server.opener, reconnectDelay: { _ in .milliseconds(10) })
        let log = followLink(link)
        await link.startConversations()
        try await eventually { await log.connects == 1 }
        server.streams.first?.end()
        try await eventually { await log.connects == 2 }
        #expect(await log.disconnects == 1)

        await link.suspend()
        try await eventually { await log.disconnects == 2 }
        await #expect(throws: RemoteError.disconnected) {
            try await link.sendConversation(RelayConversationFrame(kind: 25, payload: Data()))
        }
        await link.resume()
        try await eventually { await log.connects == 3 }
        await link.close()
    }

    @Test
    func aSilentOrUnreachableServerIsNotRemembered() async throws {
        let silent = FakeLinkServer()
        let support = RelayConversationSupport(timeout: .milliseconds(20))
        await #expect(throws: RemoteError.timedOut) {
            try await support.supportsConversations(server: "a", hello: helloFrame, open: silent.opener)
        }
        await #expect(throws: RemoteError.offline) {
            try await support.supportsConversations(server: "a", hello: helloFrame, open: { _ in throw RemoteError.offline })
        }
        let server = FakeLinkServer { FakeLinkStream { stream, _ in stream.reply(0xA0) } }
        #expect(try await support.supportsConversations(server: "a", hello: helloFrame, open: server.opener))
    }

    @Test
    func aWriteCancelledWhileQueuedIsNeverSent() async throws {
        let stream = StuckStream()
        let link = RelayServerLink(open: { use in try await use(stream) })
        let log = followLink(link)
        await link.startConversations()
        try await eventually { await log.connects == 1 }

        let first = Task { try await link.sendConversation(linkRequest(25)) }
        try await eventually { stream.written == [25] }
        let second = Task { try await link.sendConversation(linkRequest(26)) }
        try await Task.sleep(for: .milliseconds(30))
        second.cancel()
        first.cancel()
        try await Task.sleep(for: .milliseconds(30))
        stream.release()

        try await first.value
        await #expect(throws: (any Error).self) { try await second.value }
        #expect(stream.written == [25])
        #expect(!stream.startedWriteWasCancelled.withLock { $0 })
        await link.close()
    }

    @Test
    func aStuckWriteClosesTheConnectionAndAbandonsTheQueue() async throws {
        let stream = StuckStream()
        let link = RelayServerLink(open: { use in try await use(stream) },
                                   reconnectDelay: { _ in .seconds(60) }, writeTimeout: .milliseconds(100))
        let log = followLink(link)
        await link.startConversations()
        try await eventually { await log.connects == 1 }

        let first = Task { try await link.sendConversation(linkRequest(25)) }
        try await eventually { stream.written == [25] }
        let second = Task { try await link.sendConversation(linkRequest(26)) }

        try await eventually { await log.disconnects == 1 }
        // Both callers finish while the blocked send is still blocked.
        await #expect(throws: (any Error).self) { try await first.value }
        await #expect(throws: (any Error).self) { try await second.value }
        stream.release()
        try await Task.sleep(for: .milliseconds(30))
        #expect(stream.written == [25])
        await link.close()
    }

    @Test
    func aStalledConversationReaderStartsTheChannelAgainInsteadOfGrowing() async throws {
        let server = FakeLinkServer()
        let link = RelayServerLink(open: server.opener, conversationBacklogLimit: 100)
        await link.startConversations()
        try await eventually { server.streams.count == 1 }
        for _ in 0..<10 { server.streams[0].reply(0xA3, Data(repeating: 1, count: 50)) }
        try await Task.sleep(for: .milliseconds(200))

        var seen: [String] = []
        for _ in 0..<3 {
            switch await link.conversationQueue.next() {
            case .connected: seen.append("connected")
            case .disconnected: seen.append("disconnected")
            case .frame: seen.append("frame")
            case nil: seen.append("end")
            }
        }
        #expect(seen == ["disconnected", "connected", "frame"])
        await link.close()
    }

    @Test
    func cancellingAnAttachedTerminalDetachesWithoutDroppingTheConnection() async throws {
        let sessionID = UUID()
        let server = linkTerminalServer(sessionID: sessionID)
        let link = RelayServerLink(open: server.opener)
        let log = followLink(link)
        await link.startConversations()
        try await eventually { await log.connects == 1 }

        let attached = Task {
            try await link.withTerminal(clientID: linkClientID) { owner in
                _ = try await owner.attach(sessionID: sessionID, checkpoint: false)
                while true { _ = try await owner.nextEvent() }
            }
        }
        try await eventually { try server.streams.first?.requestKinds().contains(6) == true }
        try await Task.sleep(for: .milliseconds(50))
        attached.cancel()
        _ = await attached.result

        try await eventually { try server.streams.first?.requestKinds().contains(10) == true }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await log.disconnects == 0)
        #expect(server.streams.count == 1)
        await link.close()
    }

    @Test
    func aListCancelledBeforeItWasSentDoesNotSwallowTheNextReply() async throws {
        let stream = StuckStream()
        let link = RelayServerLink(open: { use in try await use(stream) })
        let log = followLink(link)
        await link.startConversations()
        try await eventually { await log.connects == 1 }

        let blocker = Task { try await link.sendConversation(linkRequest(25)) }
        try await eventually { stream.written == [25] }
        let cancelled = Task { try await link.withTerminal(clientID: linkClientID) { try await $0.sessions() } }
        try await Task.sleep(for: .milliseconds(30))
        cancelled.cancel()
        try await Task.sleep(for: .milliseconds(30))
        stream.release()
        try await blocker.value
        _ = await cancelled.result

        let listed = OSAllocatedUnfairLock<[UUID]?>(initialState: nil)
        let next = Task {
            let sessions = try await link.withTerminal(clientID: linkClientID) { try await $0.sessions() }
            listed.withLock { $0 = sessions }
        }
        try await eventually { listed.withLock { $0 } == [linkClientID] }
        next.cancel()
        await link.close()
    }

    @Test
    func resetDuringABackoffConnectsAgain() async throws {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let link = RelayServerLink(open: { _ in
            attempts.withLock { $0 += 1 }
            throw RemoteError.offline
        }, reconnectDelay: { _ in .seconds(60) })
        await link.startConversations()
        try await eventually { attempts.withLock { $0 } == 1 }
        try await Task.sleep(for: .milliseconds(30))

        await link.reset()

        try await eventually { attempts.withLock { $0 } == 2 }
        await link.close()
    }
}
