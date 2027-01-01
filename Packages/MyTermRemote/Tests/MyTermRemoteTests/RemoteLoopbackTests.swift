import Foundation
import Testing

@testable import MyTermRemote

private let scope = UUID()

private func name(_ host: String) -> String { RemoteLoopback.virtualHost(for: host, scope: scope) }

private func rewriter(_ host: String = "localhost") throws -> RemoteHTTPRewriter {
    try #require(RemoteHTTPRewriter(host: name(host)))
}

private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

@Test func virtualNamesSpellOutTheHostTheyStandFor() {
    for host in ["localhost", "127.0.0.1", "::1", "192.168.0.10", "api", String(repeating: "a", count: 80) + ".local"] {
        #expect(RemoteLoopback.realHost(name(host)) == host)
        #expect(name(host).split(separator: ".").allSatisfy { $0.count <= 63 })
    }
    #expect(RemoteLoopback.realHost("example.com") == nil)
    #expect(RemoteHTTPRewriter(host: "127.0.0.1") == nil)
}

@Test func requestHeadersNameTheRealHostAndBodiesAreUntouched() throws {
    var proxy = try rewriter()
    let virtual = name("localhost")
    let body = "see http://\(virtual):3000/"
    let sent = "POST /a?from=http://\(virtual) HTTP/1.1\r\nHost: \(virtual):3000\r\n"
        + "Origin: http://\(virtual):3000\r\nReferer: http://\(virtual):3000/page\r\n"
        + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
        + "GET /next HTTP/1.1\r\nHost: \(virtual):3000\r\n\r\n"
    // Split at every byte: a head or a body may arrive in any pieces.
    var out = Data()
    for byte in Data(sent.utf8) { out.append(proxy.outbound(Data([byte]))) }
    #expect(text(out) == "POST /a?from=http://\(virtual) HTTP/1.1\r\nHost: localhost:3000\r\n"
        + "Origin: http://localhost:3000\r\nReferer: http://localhost:3000/page\r\n"
        + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
        + "GET /next HTTP/1.1\r\nHost: localhost:3000\r\n\r\n")
}

@Test func responseHeadersNameTheVirtualHostAcrossKeptAliveAndChunkedAnswers() throws {
    var proxy = try rewriter()
    let local = name("localhost")
    let loop = name("127.0.0.1")
    _ = proxy.outbound(Data("HEAD / HTTP/1.1\r\n\r\nGET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\n\r\n".utf8))
    let head = "HTTP/1.1 200 OK\r\nContent-Length: 500\r\n\r\n"
    let chunks = "5\r\nHost:\r\n0\r\nX-Trailer: y\r\n\r\n"
    let chunked = "HTTP/1.1 302 Found\r\nLocation: http://localhost:5000/x\r\n"
        + "Access-Control-Allow-Origin: http://localhost:3000\r\n"
        + "Set-Cookie: s=1; Domain=localhost; Path=/\r\n"
        + "Content-Security-Policy: default-src 'self'; connect-src ws://127.0.0.1:3000 https://example.com\r\n"
        + "Transfer-Encoding: chunked\r\n\r\n"
    let last = "HTTP/1.1 200 OK\r\nLocation: https://example.com/localhost\r\nContent-Length: 2\r\n\r\nok"
    let out = proxy.inbound(Data((head + chunked + chunks + last).utf8))
    #expect(text(out) == head
        + "HTTP/1.1 302 Found\r\nLocation: http://\(local):5000/x\r\n"
        + "Access-Control-Allow-Origin: http://\(local):3000\r\n"
        + "Set-Cookie: s=1; Domain=\(local); Path=/\r\n"
        + "Content-Security-Policy: default-src 'self'; connect-src ws://\(loop):3000 https://example.com\r\n"
        + "Transfer-Encoding: chunked\r\n\r\n" + chunks + last)
}

@Test func upgradedAndEncryptedConnectionsArePassedOnAsTheyAre() throws {
    var upgraded = try rewriter()
    _ = upgraded.outbound(Data("GET /ws HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n".utf8))
    let frame = Data("Location: http://localhost/\r\n\r\n".utf8)
    let switching = Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n".utf8)
    #expect(upgraded.inbound(switching + frame) == switching + frame)
    #expect(upgraded.outbound(frame) == frame)

    var encrypted = try rewriter()
    let hello = Data([0x16, 0x03, 0x01, 0x00, 0x05]) + Data("Host: \(name("localhost"))\r\n\r\n".utf8)
    #expect(encrypted.outbound(hello) == hello)
    #expect(encrypted.inbound(hello) == hello)
}

@Test func answersThatNameNoHostAreLeftAsTheyAre() throws {
    var proxy = try rewriter()
    for line in ["Location: login", "Location: ../a?next=http://localhost/", "Access-Control-Allow-Origin: *",
                 "Access-Control-Allow-Origin: null", "Content-Location: index.html"] {
        let answer = "HTTP/1.1 200 OK\r\n\(line)\r\nContent-Length: 0\r\n\r\n"
        #expect(text(proxy.inbound(Data(answer.utf8))) == answer)
    }
    let moved = "HTTP/1.1 302 Found\r\nLocation: //localhost:3000/next\r\nContent-Length: 0\r\n\r\n"
    #expect(text(proxy.inbound(Data(moved.utf8))).contains("Location: //\(name("localhost")):3000/next\r\n"))
}
