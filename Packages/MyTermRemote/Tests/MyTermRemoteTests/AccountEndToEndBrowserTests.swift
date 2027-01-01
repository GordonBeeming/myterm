#if os(macOS)
import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import MyTermRemote

// Steps of `accountEndToEnd`: the browser proxy's names and headers, and what large reads and many
// downloads cost, all over the relay.

/// A tab's requests under a virtual name reach the server as a browser on that computer would send
/// them, and the answers come back under the virtual name.
func browsesThroughVirtualNames(_ server: AccountServerClient, world: EndToEndWorld,
                                control: EndToEndControl) async throws {
    let browser = AccountBrowserTunnel(server: server)
    let proxy = EndToEndProxy(try await browser.start())
    let name = RemoteLoopback.virtualHost(for: "localhost", scope: UUID())
    let port = world.pagesPort
    let origin = "http://\(name):\(port)"
    let real = "http://localhost:\(port)"
    let expected = ["host": "localhost:\(port)", "origin": real, "referer": real + "/from", "cookie": "seen=yes"]
    let headers = "Host: \(name):\(port)\r\nOrigin: \(origin)\r\nReferer: \(origin)/from\r\nCookie: seen=yes\r\n"

    // Two requests on one connection, so that the second is found where the first ends.
    try await proxy.connection(to: name, port: port) { connection in
        for _ in 0..<2 {
            try await connection.send("GET /echo HTTP/1.1\r\n\(headers)\r\n")
            let head = try await connection.head()
            let body = try await connection.body(of: head)
            #expect(try JSONDecoder().decode([String: String].self, from: body) == expected)
        }
        try await connection.send("GET /set-cookie HTTP/1.1\r\n\(headers)\r\n")
        var head = try await connection.head()
        #expect(head.lowercased().contains("set-cookie: seen=yes; domain=\(name); path=/"), "\(head)")
        _ = try await connection.body(of: head)
        try await connection.send("GET /redirect HTTP/1.1\r\n\(headers)\r\n")
        head = try await connection.head()
        #expect(head.contains("ocation: \(origin)/echo\r\n"), "\(head)")
    }

    try await proxy.connection(to: name, port: port) { connection in
        try await connection.upgrade(path: "/ws", headers: headers)
        try await connection.send(masked: "who")
        let reply = String(decoding: try await connection.through("seen=yes\"}"), as: UTF8.self)
        #expect(reply.contains("\"host\":\"localhost:\(port)\""), "\(reply)")
        #expect(reply.contains("\"origin\":\"\(real)\""), "\(reply)")
    }
    print("E2E names passed: Host, Origin, Referer and Cookie arrived as localhost, on a kept connection "
        + "and a websocket; the cookie domain and an absolute redirect came back under the tab's name")

    if let vite = world.vitePort {
        try await hotReloads(proxy, name: name, port: vite, control: control)
    } else {
        print("E2E hot reload not run: E2E_VITE is not set")
    }
    await browser.stop()
}

/// Vite's own client does exactly this: it reads its token, opens the socket, and is told of a change.
private func hotReloads(_ proxy: EndToEndProxy, name: String, port: UInt16,
                        control: EndToEndControl) async throws {
    let host = "Host: \(name):\(port)\r\n"
    func get(_ path: String) async throws -> String {
        try await proxy.connection(to: name, port: port) { connection in
            try await connection.send("GET \(path) HTTP/1.1\r\n\(host)Connection: close\r\n\r\n")
            return String(decoding: try await connection.rest(), as: UTF8.self)
        }
    }
    let client = try await get("/@vite/client")
    let token = try #require(client.firstMatch(of: /wsToken = "([^"]+)"/)?.1, "no token in Vite's client")
    // Vite only reports changes to modules a page has asked for.
    for path in ["/", "/main.js", "/version.js"] {
        #expect(try await get(path).hasPrefix("HTTP/1.1 200"), "\(path)")
    }
    try await proxy.connection(to: name, port: port) { connection in
        try await connection.upgrade(path: "/?token=\(token)",
                                     headers: "\(host)Origin: http://\(name):\(port)\r\n"
                                        + "Sec-WebSocket-Protocol: vite-hmr\r\n")
        _ = try await connection.through("\"connected\"}")
        let _: EndToEndEmpty = try await control.post("touch-vite")
        let update = String(decoding: try await connection.through("version.js"), as: UTF8.self)
        #expect(update.contains("\"update\""), "\(update)")
    }
    print("E2E hot reload passed: a real Vite server told the page's socket of a change")
}

/// Twenty downloads at once and one 50 MB file, every byte compared.
func movesBytesOverTheRelay(_ server: AccountServerClient, world: EndToEndWorld) async throws {
    let browser = AccountBrowserTunnel(server: server)
    let proxy = EndToEndProxy(try await browser.start())
    let port = world.pagesPort
    func get(_ path: String) async throws -> Data {
        try await proxy.connection(to: "127.0.0.1", port: port) { connection in
            try await connection.send("GET \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            _ = try await connection.head()
            return try await connection.rest()
        }
    }
    let sums = try JSONDecoder().decode([String].self, from: try await get("/sums"))
    var started = ContinuousClock.now
    try await withThrowingTaskGroup(of: (Int, Data).self) { group in
        for index in sums.indices { group.addTask { (index, try await get("/file/\(index)")) } }
        for try await (index, bytes) in group {
            let sum = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            #expect(sum == sums[index], "download \(index): \(bytes.count) bytes")
        }
    }
    print("E2E measure: \(sums.count) downloads of 1 MB at once in \(started.duration(to: .now))")
    await browser.stop()

    var generator = SystemRandomNumberGenerator()
    var contents = Data(capacity: 50 * 1_048_576)
    while contents.count < 50 * 1_048_576 {
        withUnsafeBytes(of: generator.next()) { contents.append(contentsOf: $0) }
    }
    let file = URL(fileURLWithPath: world.folder, isDirectory: true).appendingPathComponent("large.bin")
    try contents.write(to: file)
    started = .now
    var received = Data(capacity: contents.count)
    for try await chunk in server.fileContents(path: file.path) { received.append(chunk.data) }
    let took = started.duration(to: .now)
    #expect(received == contents, "\(received.count) bytes of \(contents.count)")
    print("E2E measure: a 50 MB file read, several pieces asked for at once, in \(took)")

    // One piece asked for at a time, as it was first built. Minutes long, so only on request.
    if ProcessInfo.processInfo.environment["E2E_MEASURE"] != nil {
        started = .now
        var offset: Int64 = 0
        var slow = Data(capacity: contents.count)
        while slow.count < contents.count {
            let chunk = try await server.readFile(path: file.path, offset: offset, length: 32_768)
            try #require(!chunk.data.isEmpty)
            slow.append(chunk.data)
            offset += Int64(chunk.data.count)
        }
        let slowTook = started.duration(to: .now)
        #expect(slow == contents)
        print("E2E measure: the same file, one piece at a time, in \(slowTook)")
    }
    try FileManager.default.removeItem(at: file)
}

private struct EndToEndProxy: Sendable {
    let port: UInt16
    let authorization: String

    init(_ endpoint: RemoteBrowserProxyEndpoint) {
        port = endpoint.port
        authorization = Data("\(endpoint.username):\(endpoint.password)".utf8).base64EncodedString()
    }

    /// One connection through the proxy to `host` as the server knows it.
    func connection<Result>(to host: String, port target: UInt16,
                            _ use: (inout EndToEndConnection) async throws -> Result) async throws -> Result {
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: "127.0.0.1", port: Int(port)) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        return try await channel.executeThenClose { inbound, outbound in
            var connection = EndToEndConnection(reader: inbound.makeAsyncIterator(), writer: outbound)
            try await connection.send("CONNECT \(host):\(target) HTTP/1.1\r\n"
                + "Proxy-Authorization: Basic \(authorization)\r\n\r\n")
            _ = try await connection.head()
            return try await use(&connection)
        }
    }
}

private struct EndToEndConnection {
    var reader: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
    let writer: NIOAsyncChannelOutboundWriter<ByteBuffer>
    private var held = Data()

    init(reader: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator,
         writer: NIOAsyncChannelOutboundWriter<ByteBuffer>) {
        self.reader = reader
        self.writer = writer
    }

    func send(_ text: String) async throws {
        try await writer.write(ByteBuffer(string: text))
    }

    private mutating func more() async throws -> Bool {
        guard let buffer = try await reader.next() else { return false }
        held.append(contentsOf: buffer.readableBytesView)
        return true
    }

    /// Everything up to and including `marker`.
    mutating func through(_ marker: String) async throws -> Data {
        while true {
            if let found = held.range(of: Data(marker.utf8)) {
                let taken = Data(held[held.startIndex..<found.upperBound])
                held = Data(held[found.upperBound...])
                return taken
            }
            try #require(try await more(), "closed before \(marker): \(String(decoding: held, as: UTF8.self))")
        }
    }

    mutating func head() async throws -> String {
        String(decoding: try await through("\r\n\r\n"), as: UTF8.self)
    }

    mutating func body(of head: String) async throws -> Data {
        let length = try #require(head.lowercased().firstMatch(of: /content-length: (\d+)/).flatMap { Int($0.1) },
                                  "no length in \(head)")
        while held.count < length { try #require(try await more(), "closed inside a body") }
        let taken = Data(held.prefix(length))
        held = Data(held.dropFirst(length))
        return taken
    }

    mutating func rest() async throws -> Data {
        while try await more() {}
        defer { held = Data() }
        return held
    }

    mutating func upgrade(path: String, headers: String) async throws {
        try await send("GET \(path) HTTP/1.1\r\n\(headers)Upgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
        let answer = try await head()
        try #require(answer.hasPrefix("HTTP/1.1 101"), "\(answer)")
    }

    /// One short masked text frame.
    func send(masked text: String) async throws {
        let mask: [UInt8] = [1, 2, 3, 4]
        let bytes = Array(text.utf8).enumerated().map { $0.element ^ mask[$0.offset % 4] }
        try await writer.write(ByteBuffer(bytes: [0x81, 0x80 | UInt8(text.utf8.count)] + mask + bytes))
    }
}
#endif
