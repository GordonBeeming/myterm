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

    // MARK: Response side, upgrades and pipelining

    private let get = { (host: String) in "GET / HTTP/1.1\r\nHost: \(host):3000\r\n\r\n" }

    private func serve(_ rewriter: inout LoopbackHTTPRewriter, _ response: String) throws -> String {
        text(try rewriter.rewriteServerBytes(Data(response.utf8)).toClient)
    }

    func testUpgradeBuffersClientBytesUntilSwitchingProtocols() throws {
        var rewriter = rewriter()
        let upgrade = "GET /ws HTTP/1.1\r\nHost: \(virtualHost):3000\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"
        let head = text(try rewriter.rewriteClientBytes(Data(upgrade.utf8)))
        XCTAssertTrue(head.contains("Host: localhost:3000\r\n"))
        let early = "early-frame"
        XCTAssertEqual(try rewriter.rewriteClientBytes(Data(early.utf8)), Data(), "Held until the server answers")
        XCTAssertFalse(rewriter.isPassthrough)
        let result = try rewriter.rewriteServerBytes(Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\nserver-frame".utf8))
        XCTAssertEqual(text(result.toUpstream), early, "Held bytes are flushed raw")
        XCTAssertEqual(text(result.toClient), "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\nserver-frame")
        XCTAssertTrue(rewriter.isPassthrough)
        let frame = "Host: \(virtualHost)\r\n\r\n"
        XCTAssertEqual(text(try rewriter.rewriteClientBytes(Data(frame.utf8))), frame)
        XCTAssertEqual(text(try rewriter.rewriteServerBytes(Data("raw".utf8)).toClient), "raw")
    }

    func testDeclinedUpgradeRewritesThePipelinedRequest() throws {
        var rewriter = rewriter()
        let upgrade = "GET / HTTP/1.1\r\nHost: \(virtualHost):3000\r\nUpgrade: h2c\r\n\r\n"
        let pipelined = "GET /b HTTP/1.1\r\nHost: \(virtualHost):3000\r\nOrigin: http://\(virtualHost):3000\r\n\r\n"
        let forwarded = text(try rewriter.rewriteClientBytes(Data((upgrade + pipelined).utf8)))
        XCTAssertEqual(forwarded, "GET / HTTP/1.1\r\nHost: localhost:3000\r\nUpgrade: h2c\r\n\r\n")
        let result = try rewriter.rewriteServerBytes(Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8))
        XCTAssertEqual(text(result.toUpstream), "GET /b HTTP/1.1\r\nHost: localhost:3000\r\nOrigin: http://localhost:3000\r\n\r\n")
        XCTAssertFalse(rewriter.isPassthrough)
        let later = text(try rewriter.rewriteClientBytes(Data(get(virtualHost).utf8)))
        XCTAssertEqual(later, "GET / HTTP/1.1\r\nHost: localhost:3000\r\n\r\n")
    }

    func testHeldUpgradeBytesAreBounded() throws {
        var rewriter = rewriter()
        _ = try rewriter.rewriteClientBytes(Data("GET / HTTP/1.1\r\nHost: \(virtualHost)\r\nUpgrade: websocket\r\n\r\n".utf8))
        XCTAssertThrowsError(try rewriter.rewriteClientBytes(Data(count: 65 * 1_024))) {
            XCTAssertEqual($0 as? LoopbackHTTPRewriter.Failure, .headTooLarge)
        }
    }

    func testResponseHeadersAreMappedBackToTheVirtualHost() throws {
        // The page at :3000 calls the API on :5000, so the browser's Origin keeps its own port.
        var rewriter = rewriter(port: 5000)
        _ = try rewriter.rewriteClientBytes(Data("GET /api HTTP/1.1\r\nHost: \(virtualHost):5000\r\nOrigin: http://\(virtualHost):3000\r\n\r\n".utf8))
        let response = "HTTP/1.1 302 Found\r\nAccess-Control-Allow-Origin: http://localhost:3000\r\n"
            + "Set-Cookie: a=b; Domain=localhost; Path=/\r\nSet-Cookie: c=d; domain=.LOCALHOST; HttpOnly\r\n"
            + "Set-Cookie: e=f; Domain=example.com\r\nLocation: http://localhost:5000/next?x=1\r\nContent-Length: 2\r\n\r\nok"
        let expected = "HTTP/1.1 302 Found\r\nAccess-Control-Allow-Origin: http://\(virtualHost):3000\r\n"
            + "Set-Cookie: a=b; Path=/\r\nSet-Cookie: c=d; HttpOnly\r\n"
            + "Set-Cookie: e=f; Domain=example.com\r\nLocation: http://\(virtualHost):5000/next?x=1\r\nContent-Length: 2\r\n\r\nok"
        XCTAssertEqual(try serve(&rewriter, response), expected)
    }

    func testForeignLocationAndOriginAreLeftAlone() throws {
        var rewriter = rewriter()
        _ = try rewriter.rewriteClientBytes(Data(get(virtualHost).utf8))
        let response = "HTTP/1.1 302 Found\r\nLocation: http://example.com/\r\nAccess-Control-Allow-Origin: *\r\n"
            + "Set-Cookie: a=b\r\nContent-Length: 0\r\n\r\n"
        XCTAssertEqual(try serve(&rewriter, response), response)
    }

    func testHeadThenGetKeepAliveFramesResponsesByRequest() throws {
        var rewriter = rewriter()
        _ = try rewriter.rewriteClientBytes(Data(("HEAD /a HTTP/1.1\r\nHost: \(virtualHost):3000\r\n\r\n" + get(virtualHost)).utf8))
        // The HEAD answer advertises a length it never sends; reading a body there would swallow the next head.
        let first = "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n"
        let second = "HTTP/1.1 200 OK\r\nLocation: http://localhost:3000/x\r\nContent-Length: 2\r\n\r\nok"
        let output = try serve(&rewriter, first + second)
        XCTAssertEqual(output, first + "HTTP/1.1 200 OK\r\nLocation: http://\(virtualHost):3000/x\r\nContent-Length: 2\r\n\r\nok")
    }

    func testInformationalAnswerDoesNotConsumeTheRequest() throws {
        var rewriter = rewriter()
        _ = try rewriter.rewriteClientBytes(Data("POST / HTTP/1.1\r\nHost: \(virtualHost):3000\r\nExpect: 100-continue\r\nContent-Length: 5\r\n\r\nhello".utf8))
        let output = try serve(&rewriter, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 201 Created\r\nLocation: http://localhost:3000/new\r\nContent-Length: 0\r\n\r\n")
        XCTAssertEqual(output, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 201 Created\r\nLocation: http://\(virtualHost):3000/new\r\nContent-Length: 0\r\n\r\n")
        _ = try rewriter.rewriteClientBytes(Data(get(virtualHost).utf8))
        XCTAssertEqual(try serve(&rewriter, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"), "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
    }

    func testNoBodyStatusesAndChunkedResponsesKeepFraming() throws {
        var rewriter = rewriter()
        for _ in 0..<3 { _ = try rewriter.rewriteClientBytes(Data(get(virtualHost).utf8)) }
        let response = "HTTP/1.1 204 No Content\r\n\r\n"
            + "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nwiki\r\n0\r\nX-T: 1\r\n\r\n"
            + "HTTP/1.1 304 Not Modified\r\nContent-Length: 99\r\nLocation: http://localhost:3000/c\r\n\r\n"
        let expected = "HTTP/1.1 204 No Content\r\n\r\n"
            + "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nwiki\r\n0\r\nX-T: 1\r\n\r\n"
            + "HTTP/1.1 304 Not Modified\r\nContent-Length: 99\r\nLocation: http://\(virtualHost):3000/c\r\n\r\n"
        var output = ""
        for byte in Data(response.utf8) { output += text(try rewriter.rewriteServerBytes(Data([byte])).toClient) }
        XCTAssertEqual(output, expected)
    }

    func testResponseWithoutLengthPassesThroughUntilClose() throws {
        var rewriter = rewriter()
        _ = try rewriter.rewriteClientBytes(Data(get(virtualHost).utf8))
        let body = "Location: http://localhost:3000/ is just text here\r\n\r\n"
        let response = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" + body
        XCTAssertEqual(try serve(&rewriter, response), response)
    }

    func testResponseWithoutARequestIsRejected() {
        var rewriter = rewriter()
        XCTAssertThrowsError(try rewriter.rewriteServerBytes(Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".utf8)))
    }

    func testOversizedResponseHeadIsRejected() throws {
        var rewriter = rewriter()
        _ = try rewriter.rewriteClientBytes(Data(get(virtualHost).utf8))
        let response = "HTTP/1.1 200 OK\r\nX-Fill: \(String(repeating: "a", count: 70 * 1_024))\r\n\r\n"
        XCTAssertThrowsError(try rewriter.rewriteServerBytes(Data(response.utf8))) {
            XCTAssertEqual($0 as? LoopbackHTTPRewriter.Failure, .headTooLarge)
        }
    }

    func testAddressAnchorRewritesBothDirectionsToThePaneHost() throws {
        let local = "abc.myterm-local.invalid"
        var rewriter = LoopbackHTTPRewriter(virtualHost: local, authorityHost: "192.168.1.20", port: 8080)
        let request = "GET / HTTP/1.1\r\nHost: \(local):8080\r\nOrigin: http://\(local):8080\r\n\r\n"
        XCTAssertEqual(text(try rewriter.rewriteClientBytes(Data(request.utf8))),
                       "GET / HTTP/1.1\r\nHost: 192.168.1.20:8080\r\nOrigin: http://192.168.1.20:8080\r\n\r\n")
        XCTAssertEqual(try serve(&rewriter, "HTTP/1.1 302 Found\r\nLocation: http://192.168.1.20:8080/a\r\nContent-Length: 0\r\n\r\n"),
                       "HTTP/1.1 302 Found\r\nLocation: http://\(local):8080/a\r\nContent-Length: 0\r\n\r\n")
        var port80 = LoopbackHTTPRewriter(virtualHost: local, authorityHost: "nas.lan", port: 80)
        XCTAssertEqual(text(try port80.rewriteClientBytes(Data("GET / HTTP/1.1\r\nHost: \(local)\r\n\r\n".utf8))),
                       "GET / HTTP/1.1\r\nHost: nas.lan\r\n\r\n")
    }

    func testInformationalAnswersDoNotEndTheUpgradeWait() throws {
        var rewriter = rewriter()
        _ = try rewriter.rewriteClientBytes(Data("GET /ws HTTP/1.1\r\nHost: \(virtualHost):3000\r\nUpgrade: websocket\r\n\r\n".utf8))
        XCTAssertEqual(try rewriter.rewriteClientBytes(Data("held".utf8)), Data())
        let early = try rewriter.rewriteServerBytes(Data("HTTP/1.1 103 Early Hints\r\nLink: </a.css>; rel=preload\r\n\r\n".utf8))
        XCTAssertEqual(early.toUpstream, Data(), "A 1xx other than 101 must not release or re-run the held bytes")
        XCTAssertFalse(rewriter.isPassthrough)
        XCTAssertEqual(try rewriter.rewriteClientBytes(Data("more".utf8)), Data(), "Still holding")
        let switched = try rewriter.rewriteServerBytes(Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n".utf8))
        XCTAssertEqual(text(switched.toUpstream), "heldmore")
        XCTAssertTrue(rewriter.isPassthrough)
        XCTAssertEqual(text(try rewriter.rewriteClientBytes(Data("frame".utf8))), "frame")
    }

    func testNamedHostCookieDomainIsPointedAtTheVirtualHost() throws {
        var named = LoopbackHTTPRewriter(virtualHost: virtualHost, authorityHost: "app.localhost", port: 3000, keepsCookieDomain: true)
        _ = try named.rewriteClientBytes(Data(get(virtualHost).utf8))
        let expiry = "HTTP/1.1 200 OK\r\nSet-Cookie: sid=; Max-Age=0; domain=app.localhost; Path=/\r\n"
            + "Set-Cookie: b=1; Domain=.App.Localhost\r\nSet-Cookie: c=1; Domain=other.example\r\nContent-Length: 0\r\n\r\n"
        let expected = "HTTP/1.1 200 OK\r\nSet-Cookie: sid=; Max-Age=0; domain=.\(virtualHost); Path=/\r\n"
            + "Set-Cookie: b=1; Domain=.\(virtualHost)\r\nSet-Cookie: c=1; Domain=other.example\r\nContent-Length: 0\r\n\r\n"
        XCTAssertEqual(try serve(&named, expiry), expected)

        var literal = LoopbackHTTPRewriter(virtualHost: virtualHost, authorityHost: "192.168.1.20", port: 3000)
        _ = try literal.rewriteClientBytes(Data(get(virtualHost).utf8))
        XCTAssertEqual(try serve(&literal, "HTTP/1.1 200 OK\r\nSet-Cookie: sid=; Max-Age=0; Domain=192.168.1.20; Path=/\r\nContent-Length: 0\r\n\r\n"),
                       "HTTP/1.1 200 OK\r\nSet-Cookie: sid=; Max-Age=0; Path=/\r\nContent-Length: 0\r\n\r\n")
    }

    func testNetworkPathLocationIsMappedForThePaneHostOnly() throws {
        var rewriter = rewriter()
        for _ in 0..<4 { _ = try rewriter.rewriteClientBytes(Data(get(virtualHost).utf8)) }
        func location(_ value: String) -> String { "HTTP/1.1 302 Found\r\nLocation: \(value)\r\nContent-Length: 0\r\n\r\n" }
        XCTAssertEqual(try serve(&rewriter, location("//localhost:3000/asset?q=1#f")), location("//\(virtualHost):3000/asset?q=1#f"))
        XCTAssertEqual(try serve(&rewriter, location("//other:3000/x")), location("//other:3000/x"))
        XCTAssertEqual(try serve(&rewriter, location("/relative/path")), location("/relative/path"))
        XCTAssertEqual(try serve(&rewriter, location("//localhost/x")), location("//\(virtualHost)/x"))
    }

    func testUnexpectedSwitchingProtocolsIsAProtocolError() throws {
        var rewriter = rewriter()
        _ = try rewriter.rewriteClientBytes(Data(get(virtualHost).utf8))
        XCTAssertThrowsError(try rewriter.rewriteServerBytes(Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n".utf8))) {
            XCTAssertEqual($0 as? LoopbackHTTPRewriter.Failure, .malformedHead)
        }
    }

    func testIPv6PaneHostIsBracketed() throws {
        let local = "abc.myterm-loopback.invalid"
        var rewriter = LoopbackHTTPRewriter(virtualHost: local, authorityHost: "[::1]", port: 8080)
        XCTAssertEqual(text(try rewriter.rewriteClientBytes(Data("GET / HTTP/1.1\r\nHost: \(local):8080\r\nOrigin: http://\(local):3000\r\n\r\n".utf8))),
                       "GET / HTTP/1.1\r\nHost: [::1]:8080\r\nOrigin: http://[::1]:3000\r\n\r\n")
        XCTAssertEqual(try serve(&rewriter, "HTTP/1.1 302 Found\r\nLocation: http://[::1]:8080/a\r\nSet-Cookie: a=b; Domain=::1\r\nContent-Length: 0\r\n\r\n"),
                       "HTTP/1.1 302 Found\r\nLocation: http://\(local):8080/a\r\nSet-Cookie: a=b\r\nContent-Length: 0\r\n\r\n")
    }

    // MARK: Virtual host and forwarder

    private let tabID = UUID(uuidString: "0b2f3c6e-6a5d-4d3e-9c1a-2f0f5f7a9b11") ?? UUID()

    private func anchor(_ text: String) throws -> NativeBrowserDestinationPolicy.LocalAnchor {
        NativeBrowserDestinationPolicy(lookup: { _ in [] }, interfaces: { [] }).anchor(for: try XCTUnwrap(URL(string: text)))
    }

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

    /// Shared with the Companion so both sides derive the same name.
    func testVirtualHostLabelVector() throws {
        let tab = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        XCTAssertEqual(CompanionLoopbackForwarder.virtualHost(scopeID: tab, anchor: try anchor("http://localhost:3000/")),
                       "1a961ffa086b03a4a16a88aa08a57295.myterm-loopback.invalid")
        XCTAssertEqual(CompanionLoopbackForwarder.virtualHost(scopeID: tab, anchor: try anchor("http://LOCALHOST./")),
                       "1a961ffa086b03a4a16a88aa08a57295.myterm-loopback.invalid", "Canonical host ignores case and trailing dots")
    }

    func testVirtualHostDiffersPerHostAndTabAndSuffixFollowsAnchorClass() throws {
        let other = UUID()
        let names = [
            CompanionLoopbackForwarder.virtualHost(scopeID: tabID, anchor: try anchor("http://localhost/")),
            CompanionLoopbackForwarder.virtualHost(scopeID: tabID, anchor: try anchor("http://app.localhost/")),
            CompanionLoopbackForwarder.virtualHost(scopeID: tabID, anchor: try anchor("http://127.0.0.2/")),
            CompanionLoopbackForwarder.virtualHost(scopeID: other, anchor: try anchor("http://localhost/")),
        ]
        XCTAssertEqual(Set(names.compactMap { $0?.split(separator: ".").first }).count, 4)
        XCTAssertTrue(try XCTUnwrap(names[2]).hasSuffix(".myterm-loopback.invalid"))
        let lan = try XCTUnwrap(CompanionLoopbackForwarder.virtualHost(scopeID: tabID, anchor: try anchor("http://192.168.1.20/")))
        XCTAssertTrue(lan.hasSuffix(".myterm-local.invalid"))
        XCTAssertTrue(lan.hasSuffix(".myterm-local.invalid") && !lan.hasSuffix(".myterm-loopback.invalid"))
        XCTAssertNil(CompanionLoopbackForwarder.virtualHost(scopeID: tabID, anchor: .none))
    }

    func testMakeAndStrictRegistration() async throws {
        XCTAssertNil(CompanionLoopbackForwarder.make(anchor: .none, scopeID: tabID, routeLabel: "t"))
        XCTAssertNil(CompanionLoopbackForwarder.make(anchor: try anchor("http://nas.lan/"), scopeID: tabID, routeLabel: "t"))
        let loopback = try XCTUnwrap(CompanionLoopbackForwarder.make(anchor: try anchor("http://localhost:3000/"), scopeID: tabID, routeLabel: "t"))
        let name = try XCTUnwrap(CompanionLoopbackForwarder.virtualHost(scopeID: tabID, anchor: try anchor("http://localhost/")))
        try await loopback.registerVirtualHost(name)
        try await loopback.registerVirtualHost(name.uppercased())
        let otherHost = try XCTUnwrap(CompanionLoopbackForwarder.virtualHost(scopeID: tabID, anchor: try anchor("http://app.localhost/")))
        let otherTab = try XCTUnwrap(CompanionLoopbackForwarder.virtualHost(scopeID: UUID(), anchor: try anchor("http://localhost/")))
        let wrongSuffix = name.replacingOccurrences(of: CompanionLoopbackForwarder.hostSuffix, with: CompanionLoopbackForwarder.localHostSuffix)
        for invalid in [otherHost, otherTab, wrongSuffix, "localhost", "x.myterm-artifact.invalid"] {
            await assertRefused(loopback, invalid)
        }
        let lan = try XCTUnwrap(CompanionLoopbackForwarder.make(anchor: try anchor("http://192.168.1.20:8080/"), scopeID: tabID, routeLabel: "t"))
        await assertRefused(lan, name)
        try await lan.registerVirtualHost(try XCTUnwrap(CompanionLoopbackForwarder.virtualHost(scopeID: tabID, anchor: try anchor("http://192.168.1.20/"))))
        await loopback.close()
        await lan.close()
    }

    func testFactoryForwarderUsesTheBracketedIPv6PaneHost() throws {
        let anchor = try anchor("http://[fd00::20]:8080/")
        let forwarder = try XCTUnwrap(CompanionLoopbackForwarder.make(anchor: anchor, scopeID: tabID, routeLabel: "t"))
        XCTAssertEqual(forwarder.authorityHost, "[fd00::20]")
    }

    func testIdleListenersAreRetiredBeforeTheBoundRefuses() async throws {
        func forwarder(grace: Duration) throws -> CompanionLoopbackForwarder {
            CompanionLoopbackForwarder(routeLabel: "t", virtualHost: "a.myterm-loopback.invalid",
                                       candidates: ["127.0.0.1"], authorityHost: "localhost", idleGrace: grace)
        }
        let recent = try forwarder(grace: .seconds(60))
        for port in 1...16 { _ = try await recent.endpoint(port: UInt16(port)) }
        do {
            _ = try await recent.endpoint(port: 17)
            XCTFail("The bound was not enforced for listeners still in their grace period")
        } catch CompanionLoopbackForwarder.ForwarderError.tooManyListeners { }
        await recent.close()

        let idle = try forwarder(grace: .zero)
        for port in 1...16 { _ = try await idle.endpoint(port: UInt16(port)) }
        for port in 17...20 { _ = try await idle.endpoint(port: UInt16(port)) }
        await idle.close()
    }

    func testSocketLevelForwardingPresentsThePaneHostAndMapsTheAnswerBack() async throws {
        let server = try HostEchoServer()
        defer { server.stop() }
        let forwarder = try XCTUnwrap(CompanionLoopbackForwarder.make(anchor: try anchor("http://localhost:3000/"), scopeID: tabID, routeLabel: "test"))
        let name = try XCTUnwrap(CompanionLoopbackForwarder.virtualHost(scopeID: tabID, anchor: try anchor("http://localhost/")))
        try await forwarder.registerVirtualHost(name)
        let endpoint = try await forwarder.endpoint(port: server.port)
        XCTAssertEqual(endpoint.0, "127.0.0.1")

        let request = "GET / HTTP/1.1\r\nHost: \(name):\(server.port)\r\nConnection: close\r\n\r\n"
        let response = try await Task.detached { try Self.exchange(port: endpoint.1, request: request) }.value
        XCTAssertTrue(response.contains("seen-host=localhost:\(server.port)"), response)
        XCTAssertTrue(response.contains("Location: http://\(name):\(server.port)/next"), response)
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
        let response = Array("HTTP/1.1 200 OK\r\nLocation: http://\(host)/next\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
        _ = Darwin.send(client, response, response.count, 0)
    }
}
