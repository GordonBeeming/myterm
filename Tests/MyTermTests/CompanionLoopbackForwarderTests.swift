import Darwin
import Foundation
import XCTest
@testable import MyTerm

final class CompanionLoopbackForwarderTests: XCTestCase {
    private let virtualHost = "0b2f3c6e-6a5d-4d3e-9c1a-2f0f5f7a9b11.myterm-loopback.invalid"

    private func rewriter(port: UInt16 = 3000) -> LoopbackHTTPRewriter {
        LoopbackHTTPRewriter(virtualHost: virtualHost, port: port)
    }

    private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    func testRewritesHostOriginAndRefererAcrossKeepAliveRequests() throws {
        var rewriter = rewriter()
        let first = "POST /api HTTP/1.1\r\nHost: \(virtualHost):3000\r\nOrigin: http://\(virtualHost):3000\r\n"
            + "Referer: http://\(virtualHost):3000/page?x=1\r\nContent-Length: 5\r\n\r\nhello"
        let second = "POST /chunks HTTP/1.1\r\nHost: \(virtualHost):3000\r\nTransfer-Encoding: chunked\r\n\r\n"
            + "4\r\nwiki\r\n5;ext=1\r\npedia\r\n0\r\nTrailer-X: 1\r\n\r\n"
        let third = "GET /after HTTP/1.1\r\nHost: \(virtualHost):3000\r\n\r\n"
        let output = text(try rewriter.rewriteClientBytes(Data((first + second + third).utf8)))
        let expected = "POST /api HTTP/1.1\r\nHost: localhost:3000\r\nOrigin: http://localhost:3000\r\n"
            + "Referer: http://localhost:3000/page?x=1\r\nContent-Length: 5\r\n\r\nhello"
            + "POST /chunks HTTP/1.1\r\nHost: localhost:3000\r\nTransfer-Encoding: chunked\r\n\r\n"
            + "4\r\nwiki\r\n5;ext=1\r\npedia\r\n0\r\nTrailer-X: 1\r\n\r\n"
            + "GET /after HTTP/1.1\r\nHost: localhost:3000\r\n\r\n"
        XCTAssertEqual(output, expected)
    }

    func testBodyBytesThatLookLikeHeadersAreNotRewritten() throws {
        var rewriter = rewriter()
        let body = "Host: \(virtualHost)\r\n\r\n"
        let request = "POST / HTTP/1.1\r\nHost: \(virtualHost):3000\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        let output = text(try rewriter.rewriteClientBytes(Data(request.utf8)))
        XCTAssertTrue(output.hasSuffix("\r\n\r\n" + body), output)
        XCTAssertTrue(output.contains("Host: localhost:3000\r\n"))
    }

    func testRequestsSplitAcrossReadsAreStillRewritten() throws {
        var rewriter = rewriter()
        let request = Data("GET / HTTP/1.1\r\nHost: \(virtualHost):3000\r\n\r\n".utf8)
        var output = Data()
        for byte in request { output.append(try rewriter.rewriteClientBytes(Data([byte]))) }
        XCTAssertEqual(text(output), "GET / HTTP/1.1\r\nHost: localhost:3000\r\n\r\n")
    }

    func testHeaderNamesAreCaseInsensitiveAndKeepTheirSpelling() throws {
        var rewriter = rewriter()
        let request = "GET / HTTP/1.1\r\nhOsT: \(virtualHost):3000\r\nORIGIN: HTTP://\(virtualHost.uppercased()):3000\r\n"
            + "referer:http://\(virtualHost):3000/a\r\n\r\n"
        let output = text(try rewriter.rewriteClientBytes(Data(request.utf8)))
        XCTAssertEqual(output, "GET / HTTP/1.1\r\nhOsT: localhost:3000\r\nORIGIN: http://localhost:3000\r\n"
            + "referer: http://localhost:3000/a\r\n\r\n")
    }

    func testOriginKeepsItsOwnPortAndForeignOriginsAreUntouched() throws {
        var rewriter = rewriter(port: 5000)
        let request = "GET / HTTP/1.1\r\nHost: \(virtualHost):5000\r\nOrigin: http://\(virtualHost):3000\r\n\r\n"
            + "GET / HTTP/1.1\r\nHost: \(virtualHost):5000\r\nOrigin: http://example.com\r\n\r\n"
        let output = text(try rewriter.rewriteClientBytes(Data(request.utf8)))
        XCTAssertTrue(output.contains("Origin: http://localhost:3000\r\n"), output)
        XCTAssertTrue(output.contains("Origin: http://example.com\r\n"), output)
    }

    func testPortEightyHostHasNoPortSuffix() throws {
        var rewriter = rewriter(port: 80)
        let output = text(try rewriter.rewriteClientBytes(Data("GET / HTTP/1.1\r\nHost: \(virtualHost)\r\n\r\n".utf8)))
        XCTAssertEqual(output, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    }

    func testUpgradeRequestSwitchesToPassthroughOnSwitchingProtocols() throws {
        var rewriter = rewriter()
        let upgrade = "GET /ws HTTP/1.1\r\nHost: \(virtualHost):3000\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        let head = text(try rewriter.rewriteClientBytes(Data(upgrade.utf8)))
        XCTAssertTrue(head.contains("Host: localhost:3000\r\n"))
        XCTAssertFalse(rewriter.isPassthrough, "Passthrough waits for the server's answer")
        try rewriter.serverBytes(Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n".utf8))
        XCTAssertTrue(rewriter.isPassthrough)
        let frame = "Host: \(virtualHost)\r\n\r\n"
        XCTAssertEqual(text(try rewriter.rewriteClientBytes(Data(frame.utf8))), frame)
    }

    func testDeclinedUpgradeResumesRewriting() throws {
        var rewriter = rewriter()
        _ = try rewriter.rewriteClientBytes(Data("GET / HTTP/1.1\r\nHost: \(virtualHost):3000\r\nUpgrade: h2c\r\n\r\n".utf8))
        try rewriter.serverBytes(Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))
        XCTAssertFalse(rewriter.isPassthrough)
        let next = text(try rewriter.rewriteClientBytes(Data("GET /b HTTP/1.1\r\nHost: \(virtualHost):3000\r\n\r\n".utf8)))
        XCTAssertEqual(next, "GET /b HTTP/1.1\r\nHost: localhost:3000\r\n\r\n")
    }

    func testOversizedHeadIsRejected() {
        var rewriter = rewriter()
        let filler = String(repeating: "a", count: 70 * 1_024)
        let request = "GET / HTTP/1.1\r\nHost: \(virtualHost)\r\nX-Fill: \(filler)\r\n\r\n"
        XCTAssertThrowsError(try rewriter.rewriteClientBytes(Data(request.utf8))) {
            XCTAssertEqual($0 as? LoopbackHTTPRewriter.Failure, .headTooLarge)
        }
    }

    func testUnterminatedHeadIsBoundedWhileBuffering() {
        var rewriter = rewriter()
        let chunk = Data(String(repeating: "a", count: 16 * 1_024).utf8)
        XCTAssertNoThrow(try rewriter.rewriteClientBytes(Data("GET / HTTP/1.1\r\nX: ".utf8)))
        var failure: Error?
        for _ in 0..<8 {
            do { _ = try rewriter.rewriteClientBytes(chunk) } catch { failure = error; break }
        }
        XCTAssertEqual(failure as? LoopbackHTTPRewriter.Failure, .headTooLarge)
    }

    func testMalformedHeadsAreRejected() {
        let bad = [
            "NOTHTTP\r\n\r\n",
            "GET / HTTP/1.1\r\nno-colon-line\r\n\r\n",
            "GET / HTTP/1.1\r\nContent-Length: 4\r\nContent-Length: 5\r\n\r\n",
            "GET / HTTP/1.1\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n",
            "GET / HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\nX: b\r\n\r\n",
        ]
        for request in bad {
            var rewriter = rewriter()
            XCTAssertThrowsError(try rewriter.rewriteClientBytes(Data(request.utf8)), request)
        }
    }

    private let tabID = UUID(uuidString: "0b2f3c6e-6a5d-4d3e-9c1a-2f0f5f7a9b11") ?? UUID()

    private func assertRefused(_ forwarder: CompanionLoopbackForwarder, _ host: String,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await forwarder.registerVirtualHost(host)
            XCTFail("\(host) accepted", file: file, line: line)
        } catch CompanionLoopbackForwarder.ForwarderError.forbidden {
        } catch {
            XCTFail("Unexpected \(error)", file: file, line: line)
        }
    }

    func testOnlyTheTabIDNameIsAccepted() async throws {
        let forwarder = CompanionLoopbackForwarder(routeLabel: "test", tabID: tabID)
        try await forwarder.registerVirtualHost(virtualHost)
        try await forwarder.registerVirtualHost(virtualHost.uppercased())
        // A restarted phone proxy presents the same name again.
        try await forwarder.registerVirtualHost(virtualHost)
        for invalid in [UUID().uuidString.lowercased() + "." + CompanionLoopbackForwarder.hostSuffix,
                        "localhost", "x.myterm-artifact.invalid"] {
            await assertRefused(forwarder, invalid)
        }
        await forwarder.close()
    }

    func testLoopbackAndLocalSuffixesAreNotInterchangeable() async throws {
        let loopback = CompanionLoopbackForwarder(routeLabel: "test", tabID: tabID)
        let local = CompanionLoopbackForwarder(routeLabel: "test", tabID: tabID, target: .addresses(["192.168.1.20"]),
                                               authorityHost: "192.168.1.20")
        let localName = virtualHost.replacingOccurrences(of: CompanionLoopbackForwarder.hostSuffix,
                                                         with: CompanionLoopbackForwarder.localHostSuffix)
        await assertRefused(loopback, localName)
        await assertRefused(local, virtualHost)
        try await local.registerVirtualHost(localName)
    }

    func testMakeBuildsForwardersFromAnchors() throws {
        let url = try XCTUnwrap(URL(string: "http://192.168.1.20:8080/"))
        XCTAssertNil(CompanionLoopbackForwarder.make(anchor: .none, url: url, tabID: tabID, routeLabel: "t"))
        XCTAssertNotNil(CompanionLoopbackForwarder.make(anchor: .loopback, url: url, tabID: tabID, routeLabel: "t"))
        XCTAssertNotNil(CompanionLoopbackForwarder.make(anchor: .address([Data([192, 168, 1, 20])]), url: url,
                                                        tabID: tabID, routeLabel: "t"))
        XCTAssertNil(CompanionLoopbackForwarder.make(anchor: .address([]), url: url, tabID: tabID, routeLabel: "t"))
    }

    func testAddressAnchorRewritesHostToThePaneHost() throws {
        let local = "\(tabID.uuidString.lowercased()).myterm-local.invalid"
        var rewriter = LoopbackHTTPRewriter(virtualHost: local, authorityHost: "192.168.1.20", port: 8080)
        let request = "GET / HTTP/1.1\r\nHost: \(local):8080\r\nOrigin: http://\(local):8080\r\n\r\n"
        XCTAssertEqual(text(try rewriter.rewriteClientBytes(Data(request.utf8))),
                       "GET / HTTP/1.1\r\nHost: 192.168.1.20:8080\r\nOrigin: http://192.168.1.20:8080\r\n\r\n")
        var port80 = LoopbackHTTPRewriter(virtualHost: local, authorityHost: "nas.lan", port: 80)
        XCTAssertEqual(text(try port80.rewriteClientBytes(Data("GET / HTTP/1.1\r\nHost: \(local)\r\n\r\n".utf8))),
                       "GET / HTTP/1.1\r\nHost: nas.lan\r\n\r\n")
    }

    func testIPv6PaneHostIsBracketed() throws {
        let url = try XCTUnwrap(URL(string: "http://[fd00::20]:8080/"))
        let pinned = NativeBrowserDestinationPolicy.addressTexts([Data([0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x20])])
        XCTAssertEqual(pinned, ["fd00::20"])
        XCTAssertNotNil(CompanionLoopbackForwarder.make(anchor: .address([Data([0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x20])]),
                                                        url: url, tabID: tabID, routeLabel: "t"))
        let local = "\(tabID.uuidString.lowercased()).myterm-local.invalid"
        var rewriter = LoopbackHTTPRewriter(virtualHost: local, authorityHost: "[fd00::20]", port: 8080)
        XCTAssertEqual(text(try rewriter.rewriteClientBytes(Data("GET / HTTP/1.1\r\nHost: \(local):8080\r\n\r\n".utf8))),
                       "GET / HTTP/1.1\r\nHost: [fd00::20]:8080\r\n\r\n")
    }

    func testSocketLevelForwardingPresentsLocalhostToTheServer() async throws {
        let server = try HostEchoServer()
        defer { server.stop() }
        let forwarder = CompanionLoopbackForwarder(routeLabel: "test", tabID: tabID)
        let endpoint = try await forwarder.endpoint(port: server.port)
        XCTAssertEqual(endpoint.0, "127.0.0.1")

        let request = "GET / HTTP/1.1\r\nHost: \(virtualHost):\(server.port)\r\nConnection: close\r\n\r\n"
        let response = try await Task.detached { try Self.exchange(port: endpoint.1, request: request) }.value
        XCTAssertTrue(response.contains("seen-host=localhost:\(server.port)"), response)
        await forwarder.close()
    }

    private static func exchange(port: UInt16, request: String) throws -> String {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { Darwin.close(descriptor) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
        let bytes = Array(request.utf8)
        guard Darwin.send(descriptor, bytes, bytes.count, 0) == bytes.count else { throw POSIXError(.EPIPE) }
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = Darwin.recv(descriptor, &buffer, buffer.count, 0)
            if count <= 0 { break }
            received.append(contentsOf: buffer[0..<count])
        }
        return String(decoding: received, as: UTF8.self)
    }
}

/// Answers one request with the Host header it saw, then closes.
private final class HostEchoServer: @unchecked Sendable {
    let port: UInt16
    private let descriptor: Int32

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(descriptor, 4) == 0 else { Darwin.close(descriptor); throw POSIXError(.EADDRINUSE) }
        var bound4 = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &bound4) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else { Darwin.close(descriptor); throw POSIXError(.EIO) }
        self.descriptor = descriptor
        self.port = UInt16(bigEndian: bound4.sin_port)
        Thread.detachNewThread { [descriptor] in Self.serve(descriptor) }
    }

    func stop() { Darwin.close(descriptor) }

    private static func serve(_ listener: Int32) {
        let client = accept(listener, nil, nil)
        guard client >= 0 else { return }
        defer { Darwin.close(client) }
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while received.range(of: Data("\r\n\r\n".utf8)) == nil {
            let count = Darwin.recv(client, &buffer, buffer.count, 0)
            if count <= 0 { return }
            received.append(contentsOf: buffer[0..<count])
        }
        let head = String(decoding: received, as: UTF8.self)
        let host = head.components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("host:") }
            .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) } ?? "none"
        let body = "seen-host=\(host)"
        let response = Array("HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        _ = Darwin.send(client, response, response.count, 0)
    }
}
