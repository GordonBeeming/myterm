import Foundation
import MyTermCore
import MyTermRemote
import Network
import XCTest
@testable import MyTerm

private actor ArtifactListenerFailureOnce {
    enum Failure: Error { case startup }
    private(set) var attempts = 0
    func make(_ parameters: NWParameters) async throws -> NWListener {
        attempts += 1
        if attempts == 1 {
            try await Task.sleep(for: .milliseconds(40))
            throw Failure.startup
        }
        return try NWListener(using: parameters)
    }
}

final class CompanionBrowserArtifactTests: XCTestCase {
    func testArtifactSiblingResourcesAndTraversalAreScoped() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("index.html")
        try Data("<h1>Remote artifact</h1>".utf8).write(to: file)
        try Data("body{color:red}".utf8).write(to: root.appendingPathComponent("app.css"))
        let artifact = try CompanionBrowserArtifact(selectedFile: file)
        XCTAssertEqual(try artifact.read(path: "/app.css").0, Data("body{color:red}".utf8))
        XCTAssertThrowsError(try artifact.read(path: "/../secret"))
        XCTAssertThrowsError(try artifact.read(path: "/%2e%2e/secret"))
        XCTAssertThrowsError(try artifact.read(path: "/app%00.css"))
        XCTAssertThrowsError(try artifact.read(path: "/.ssh/id_rsa"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: root.deletingLastPathComponent())
        XCTAssertThrowsError(try artifact.read(path: "/escape/index.html"))
        let response = artifact.response(to: Data("GET /app.css HTTP/1.1\r\nHost: myterm-artifact.invalid\r\n\r\n".utf8))
        XCTAssertTrue(String(decoding: response, as: UTF8.self).contains("200 OK"))
        XCTAssertTrue(String(decoding: response, as: UTF8.self).contains("script-src 'none'"))
        let rejected = artifact.response(to: Data("POST /index.html HTTP/1.1\r\n\r\n".utf8))
        XCTAssertTrue(String(decoding: rejected, as: UTF8.self).contains("405 Method Not Allowed"))
    }

    func testFailedArtifactStartupCanRetryWithSharedWaitersAndServeHTTP() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("index.html")
        let payload = Data("Recovered artifact".utf8)
        try payload.write(to: file)
        let factory = ArtifactListenerFailureOnce()
        let server = CompanionBrowserArtifactServer(artifact: try CompanionBrowserArtifact(selectedFile: file),
            listenerFactory: { try await factory.make($0) })
        func startupFails() async -> Bool {
            do { _ = try await server.endpoint(); return false }
            catch ArtifactListenerFailureOnce.Failure.startup { return true }
            catch { return false }
        }
        async let first = startupFails()
        async let second = startupFails()
        async let third = startupFails()
        let failures = await [first, second, third]
        XCTAssertTrue(failures.allSatisfy { $0 })
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            let (_, port) = try await server.endpoint()
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/index.html"))
            let host = UUID().uuidString.lowercased() + "." + CompanionBrowserArtifact.hostname
            try await server.registerVirtualOrigin(host)
            var request = URLRequest(url: url)
            request.setValue(host, forHTTPHeaderField: "Host")
            let (bytes, response) = try await session.data(for: request)
            XCTAssertEqual(bytes, payload)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let attempts = await factory.attempts
            XCTAssertEqual(attempts, 2)
            await server.close()
            do { _ = try await server.endpoint(); XCTFail("Closed listeners cannot retry") }
            catch is CancellationError { }
            let finalAttempts = await factory.attempts
            XCTAssertEqual(finalAttempts, 2)
        } catch { await server.close(); throw error }
    }

    func testNativeArtifactHostCapabilityMustBeRegistered() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("index.html")
        try Data("Native secure artifact".utf8).write(to: file)
        let server = CompanionBrowserArtifactServer(artifact: try CompanionBrowserArtifact(selectedFile: file))
        let (_, port) = try await server.endpoint()
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/index.html"))
        let host = UUID().uuidString.lowercased() + "." + CompanionBrowserArtifact.hostname
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        do {
            var request = URLRequest(url: url)
            let (_, bare) = try await session.data(for: request)
            XCTAssertEqual((bare as? HTTPURLResponse)?.statusCode, 403)
            request.setValue(CompanionBrowserArtifact.hostname, forHTTPHeaderField: "Host")
            let (_, base) = try await session.data(for: request)
            XCTAssertEqual((base as? HTTPURLResponse)?.statusCode, 403)
            request.setValue(host, forHTTPHeaderField: "Host")
            let (_, unknown) = try await session.data(for: request)
            XCTAssertEqual((unknown as? HTTPURLResponse)?.statusCode, 403)
            try await server.registerVirtualOrigin(host)
            let (bytes, registered) = try await session.data(for: request)
            XCTAssertEqual((registered as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(bytes, Data("Native secure artifact".utf8))
            XCTAssertEqual((registered as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cross-Origin-Resource-Policy"), "same-origin")
            request.setValue("http://untrusted.example", forHTTPHeaderField: "Origin")
            let (_, rejected) = try await session.data(for: request)
            XCTAssertEqual((rejected as? HTTPURLResponse)?.statusCode, 403)
            request.setValue(nil, forHTTPHeaderField: "Origin")
            for _ in 0..<8 {
                try await server.registerVirtualOrigin(UUID().uuidString.lowercased() + "." + CompanionBrowserArtifact.hostname)
            }
            let (_, retired) = try await session.data(for: request)
            XCTAssertEqual((retired as? HTTPURLResponse)?.statusCode, 403,
                           "Repeated connections retire old capabilities without exhausting the session")
            await server.close()
        } catch { await server.close(); throw error }
    }

    func testBrowserRouteRejectsTerminalOrMissingTargets() throws {
        XCTAssertThrowsError(try CompanionBrowserRoute(MessageMetadata(hostID: UUID(), runtimeID: UUID())))
        XCTAssertThrowsError(try CompanionBrowserRoute(MessageMetadata(hostID: UUID(), runtimeID: UUID(),
            sessionID: UUID(), workspaceID: UUID(), groupID: UUID(), tabID: UUID())))
    }
}
