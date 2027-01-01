import Foundation
import XCTest
@testable import MyTermCore

@MainActor
final class ConversationCatalogueSessionOfflineTests: XCTestCase {
    private func start(features: [String]? = nil, route: [String]? = nil, relayed: Bool = false)
        async throws -> (ConversationSession, ScriptedConversationTransport) {
        let transport = try ScriptedConversationTransport(jsonl: ConversationFixture.data(), isRelayed: relayed)
        if let features { await transport.setFeatures(features) }
        await transport.setRouteFeatures(route)
        let session = ConversationSession(transport: transport, client: .init(name: "Tester", kind: .test))
        session.start()
        addTeardownBlock { @MainActor in session.stop() }
        for _ in 0..<1000 {
            if case .ready = session.connection { return (session, transport) }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw ConversationSessionError.timedOut
    }

    func testTheCatalogueIsAskedForByConversationOrByFolder() async throws {
        let (session, transport) = try await start()
        XCTAssertTrue(session.supports(ConversationFeature.catalogue))
        let started = try await session.catalogue(conversation: "conv-1")
        XCTAssertEqual(started, ScriptedConversationTransport.sampleCatalogue)
        _ = try await session.catalogue(agent: .scripted, baseFolder: "/w", project: "demo",
                                        profile: "work", refresh: true)
        let bodies = try await transport.requests(of: .catalogue).map {
            try JSONDecoder().decode(ConversationRequest.Catalogue.self, from: $0.payload)
        }
        XCTAssertEqual(bodies.map(\.conversation), ["conv-1", nil])
        XCTAssertEqual(bodies.map(\.refresh), [nil, true])
        XCTAssertEqual(bodies.last?.project, "demo")
        XCTAssertEqual(bodies.last?.profile, "work")
    }

    func testARelayedClientUsesOnlyWhatTheServerAndTheRouteBothList() async throws {
        let catalogue = ConversationFeature.catalogue
        let groups = ConversationFeature.promptGroups
        let (olderRoute, _) = try await start(relayed: true)
        XCTAssertEqual(olderRoute.serverFeatures, [])
        let (partRoute, _) = try await start(route: [catalogue], relayed: true)
        XCTAssertEqual(partRoute.serverFeatures, [catalogue])
        let (olderHost, _) = try await start(features: [], route: [catalogue, groups], relayed: true)
        XCTAssertEqual(olderHost.serverFeatures, [])
        let (direct, _) = try await start()
        XCTAssertEqual(direct.serverFeatures, [catalogue, ConversationFeature.end, ConversationFeature.images, groups,
                                               ConversationFeature.steer, ConversationFeature.stopBackground])
    }

    func testAServerWithoutTheFeatureIsNeverAsked() async throws {
        let (session, transport) = try await start(features: [])
        let catalogue = try await session.catalogue(agent: .claude, baseFolder: "/w")
        XCTAssertEqual(catalogue.state, .unavailable)
        XCTAssertEqual(catalogue.agent, .claude)
        XCTAssertNotNil(catalogue.message)
        let requests = await transport.requests(of: .catalogue)
        XCTAssertTrue(requests.isEmpty)
    }
}
