#if os(macOS)
import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import MyTermRemote

// Runs only under script/test_account_end_to_end.sh, which starts a real myterm-server and the
// Worker and answers for the person's browser and the `approve` command.
private let controlAddress = ProcessInfo.processInfo.environment["MYTERM_E2E_CONTROL"]

/// An active store picks up another device's write with nothing telling it to.
private func refreshesByItself(first: EndToEndDevice, second: EndToEndDevice, folder: URL) async throws {
    let watching = first.store(cache: folder.appendingPathComponent("watching.json"))
    let writing = second.store(cache: folder.appendingPathComponent("writing.json"))
    await watching.setActive(true)
    try await eventually("the watching store's first read") { await watching.current != nil }
    try await writing.refresh()
    try await writing.edit { $0.folders.append(.init(id: "later", title: "Written meanwhile", order: 3)) }
    try await writing.refresh()
    let written = ContinuousClock.now
    try await eventually("the periodic refresh") {
        await watching.current?.folders.contains { $0.id == "later" } == true
    }
    let took = written.duration(to: .now)
    #expect(took < AccountLayoutStore.refreshInterval + .seconds(5))
    print("E2E refresh passed: an active store saw another device's write after \(took.components.seconds) s")
    await watching.close()
    await writing.close()
}

extension AccountServerClient {
    func sessionIDs() async throws -> Set<UUID> {
        Set(try await sessions().compactMap { UUID(uuidString: $0.id) })
    }
}

struct EndToEndServer: Decodable, Sendable {
    let id: String
    let signingKey: String
    let name: String
    let folder: String
}

struct EndToEndEmpty: Decodable, Sendable {}

struct EndToEndOwners: Decodable, Sendable { let current, earlier: [Int32] }

struct EndToEndOldShell: Decodable, Sendable { let session: UUID; let pid: Int32 }

struct EndToEndWorld: Decodable, Sendable {
    let relayOrigin: String
    let server: EndToEndServer
    let localHTTPPort: UInt16
    let localAPIPort: UInt16
    let pagesPort: UInt16
    /// Set when the run was given a Vite to start.
    let vitePort: UInt16?
    let oldHost: Bool
    let oldConversation: String?
    /// The earlier release's session owner, when one serves the first server's terminals.
    let ownerPid: Int32?
    let oldShell: EndToEndOldShell?
    /// The run's own folder for this side's files, removed with the rest of the run.
    let folder: String
}

func eventually(_ what: String, isolation: isolated (any Actor)? = #isolation,
                        _ done: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(90))
    var last = "not yet"
    while ContinuousClock.now < deadline {
        do {
            if try await done() { return }
        } catch {
            last = String(describing: error)
        }
        try await Task.sleep(for: .seconds(1))
    }
    throw EndToEndFailure(description: "never: \(what); \(last)")
}

/// Images and one other file, sent to a server.
struct Attachments {
    var images: [(name: String, path: String)] = []
    var file = ""
    var contents: [Data] = []

    var paths: [String] { images.map(\.path) + [file] }
    /// What the scripted agent says of each one it can read.
    var readings: [String] {
        zip(images.map(\.name) + ["File 1"], contents).map { "read \($0) \($1.count)" }
    }

    func text(_ said: String) -> String { "\(said)\n[File 1] is \(file)" }

    static func upload(to server: AccountServerClient, images: Int, conversation: String,
                       folder: URL) async throws -> Attachments {
        var sent = Attachments()
        for index in 1...images {
            let bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
                + Data(repeating: UInt8(index), count: 30_000 + index)
            let path = try await server.uploadImage(bytes, conversation: conversation)
            sent.images.append(("Image \(index)", path))
            sent.contents.append(bytes)
        }
        let bytes = Data((0..<70_000).map { (index: Int) -> UInt8 in UInt8(truncatingIfNeeded: index) })
        let url = folder.appendingPathComponent("report-\(UUID().uuidString).csv")
        try bytes.write(to: url)
        sent.file = try await server.uploadFile(url, name: "report.csv", conversation: conversation)
        sent.contents.append(bytes)
        return sent
    }
}

/// One server's conversations over the existing conversation protocol.
actor EndToEndConversation {
    private let link: RelayServerLink
    private let name: String
    private var seen = ""
    private var connections = 0
    private var replies: [String: (kind: UInt8, payload: Data)] = [:]
    private var promptID: String?
    private var reader: Task<Void, Never>?
    private var requests = 0
    private(set) var features: [String] = []
    /// What a client over the relay may use: what both the host and the route carrying it offer.
    private(set) var usable: Set<String> = []

    private init(link: RelayServerLink, name: String) {
        self.link = link
        self.name = name
    }

    static func open(_ server: AccountServerClient, name: String) async throws -> EndToEndConversation {
        let conversation = EndToEndConversation(link: server.conversations(), name: name)
        try await conversation.start()
        return conversation
    }

    private func start() async throws {
        let events = link.conversationEvents
        reader = Task {
            for await event in events { receive(event) }
        }
        await link.startConversations()
        try await reconnected(after: 0)
    }

    private func receive(_ event: RelayConversationEvent) {
        switch event {
        case .connected: connections += 1
        case .disconnected: break
        case .frame(let frame):
            seen += String(decoding: frame.payload, as: UTF8.self)
            let object: Any
            do { object = try JSONSerialization.jsonObject(with: frame.payload) }
            catch { return }
            guard let body = object as? [String: Any] else { return }
            if let id = body["id"] as? String { replies[id] = (frame.kind, frame.payload) }
            if let event = body["event"] as? [String: Any], event["options"] != nil,
               let prompt = event["prompt"] as? String {
                promptID = prompt
            }
        }
    }

    private func until(_ what: String, _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while !done() {
            guard ContinuousClock.now < deadline else {
                throw EndToEndFailure(description: "no \(what) in \(name): \(seen.suffix(900))")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Waits for a connection beyond the first `count`, then says hello on it.
    func reconnected(after count: Int) async throws {
        try await until("connection") { connections > count }
        try await eventually("\(name) says hello") {
            let reply = try await self.request(24, ["protocol": 1, "client": ["name": self.name, "kind": "test"]])
            let body = try JSONSerialization.jsonObject(with: reply) as? [String: Any]
            await self.learned(body?["features"] as? [String] ?? [], route: body?["routeFeatures"] as? [String])
            return true
        }
    }

    private func learned(_ features: [String], route: [String]?) {
        self.features = features
        usable = route.map { Set(features).intersection($0) } ?? []
    }

    private func request(_ kind: UInt8, _ body: [String: any Sendable]) async throws -> Data {
        requests += 1
        let id = "\(name)-\(requests)-\(UUID().uuidString)"
        var full: [String: Any] = body
        full["id"] = id
        try await link.sendConversation(RelayConversationFrame(
            kind: kind, payload: try JSONSerialization.data(withJSONObject: full)))
        try await until("answer to request \(kind)") { replies[id] != nil }
        guard let reply = replies.removeValue(forKey: id), reply.kind != 0xa2 else {
            throw EndToEndFailure(description: "request \(kind) refused: \(seen.suffix(400))")
        }
        return reply.payload
    }

    private func result(_ payload: Data) throws -> [String: Any] {
        let body = try JSONSerialization.jsonObject(with: payload) as? [String: Any]
        return body?["result"] as? [String: Any] ?? [:]
    }

    func create(folder: String) async throws -> String {
        let made = try result(await request(27, ["agent": "scripted", "baseFolder": folder, "folder": folder]))
        let summary = made["conversation"] as? [String: Any] ?? made["summary"] as? [String: Any] ?? made
        guard let id = made["conversation"] as? String ?? summary["id"] as? String else {
            throw EndToEndFailure(description: "no conversation id in \(made)")
        }
        try await subscribe(id)
        return id
    }

    func subscribe(_ conversation: String) async throws {
        _ = try await request(28, ["conversation": conversation, "after": 0])
    }

    func list() async throws -> String {
        String(decoding: try await request(25, [:]), as: UTF8.self)
    }

    /// Images go beside the text only where `ConversationSession` and the Mac and phone views
    /// would send them so; elsewhere they are named in it, and the agent gets no image.
    func send(_ conversation: String, _ text: String, images: [(name: String, path: String)] = []) async throws {
        let attaches = usable.contains("images") && usable.contains("uploadedImages")
        let lines = attaches ? [] : images.map { "[\($0.name)] is \($0.path)" }
        _ = try await request(31, ["conversation": conversation,
                                   "text": ([text] + lines).joined(separator: "\n"),
                                   "images": attaches ? images.map { ["name": $0.name, "path": $0.path] } : []])
    }

    /// How often the server's list names a conversation.
    func count(listed conversation: String) async throws -> Int {
        try await list().components(separatedBy: "\"id\":\"\(conversation)\"").count - 1
    }

    func prompt() async throws -> String {
        try await until("question") { promptID != nil }
        return promptID ?? ""
    }

    func answer(_ conversation: String, prompt: String, choice: String) async throws {
        _ = try await request(32, ["conversation": conversation, "prompt": prompt, "decision": ["choice": choice]])
    }

    func mark() -> Int { seen.utf8.count }

    func wait(for expected: String, after mark: Int = 0) async throws {
        try await until(expected) {
            String(decoding: Data(seen.utf8).dropFirst(mark), as: UTF8.self).contains(expected)
        }
    }

    func close() async {
        reader?.cancel()
        await link.close()
    }
}

/// HTTP and a websocket through the browser proxy, as a web view would use them.
private func browse(_ server: AccountServerClient, port: UInt16) async throws {
    let browser = AccountBrowserTunnel(server: server)
    let proxy = try await browser.start()
    let credentials = Data("\(proxy.username):\(proxy.password)".utf8).base64EncodedString()
    let connect = "CONNECT 127.0.0.1:\(port) HTTP/1.1\r\nProxy-Authorization: Basic \(credentials)\r\n\r\n"
    for webSocket in [false, true] {
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connect(host: "127.0.0.1", port: Int(proxy.port)) { channel in
                channel.eventLoop.makeCompletedFuture {
                    try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
                }
            }
        try await channel.executeThenClose { inbound, outbound in
            var reader = inbound.makeAsyncIterator()
            var received = Data()
            func read(through expected: String) async throws {
                while received.range(of: Data(expected.utf8)) == nil {
                    let buffer = try #require(try await reader.next())
                    received.append(contentsOf: buffer.readableBytesView)
                }
            }
            try await outbound.write(ByteBuffer(string: connect))
            try await read(through: "\r\n\r\n")
            received = Data()
            if webSocket {
                try await outbound.write(ByteBuffer(string: "GET /socket HTTP/1.1\r\nHost: local\r\n"
                    + "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                    + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"))
                try await read(through: "101 Switching Protocols")
                try await read(through: "\r\n\r\n")
                // One masked text frame.
                let mask: [UInt8] = [1, 2, 3, 4]
                let text = Array("ping".utf8)
                let masked = text.enumerated().map { $0.element ^ mask[$0.offset % 4] }
                try await outbound.write(ByteBuffer(bytes: [0x81, 0x80 | UInt8(text.count)] + mask + masked))
                try await read(through: "echo:ping")
            } else {
                try await outbound.write(ByteBuffer(string:
                    "GET /page HTTP/1.1\r\nHost: local\r\nConnection: close\r\n\r\n"))
                try await read(through: "hello from /page")
            }
        }
    }
    await browser.stop()
}

/// One connection through the browser proxy to a port on the server's computer.
private func proxied<Result>(
    _ proxy: (port: UInt16, authorization: String), to port: UInt16,
    _ use: (NIOAsyncChannelOutboundWriter<ByteBuffer>, inout NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator)
        async throws -> Result
) async throws -> Result {
    let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .connect(host: "127.0.0.1", port: Int(proxy.port)) { channel in
            channel.eventLoop.makeCompletedFuture {
                try NIOAsyncChannel<ByteBuffer, ByteBuffer>(wrappingChannelSynchronously: channel)
            }
        }
    return try await channel.executeThenClose { inbound, outbound in
        var reader = inbound.makeAsyncIterator()
        try await outbound.write(ByteBuffer(string: "CONNECT 127.0.0.1:\(port) HTTP/1.1\r\n"
            + "Proxy-Authorization: Basic \(proxy.authorization)\r\n\r\n"))
        _ = try await received(through: "\r\n\r\n", &reader)
        return try await use(outbound, &reader)
    }
}

private func received(
    through expected: String, _ reader: inout NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
) async throws -> Data {
    var data = Data()
    while data.range(of: Data(expected.utf8)) == nil {
        let buffer = try #require(try await reader.next(), "closed before \(expected)")
        data.append(contentsOf: buffer.readableBytesView)
    }
    return data
}

private func get(_ path: String, port: UInt16, through proxy: (port: UInt16, authorization: String)) async throws -> Data {
    try await proxied(proxy, to: port) { outbound, reader in
        try await outbound.write(ByteBuffer(string:
            "GET \(path) HTTP/1.1\r\nHost: localhost:\(port)\r\nConnection: close\r\n\r\n"))
        var data = Data()
        while let buffer = try await reader.next() { data.append(contentsOf: buffer.readableBytesView) }
        let head = try #require(data.range(of: Data("\r\n\r\n".utf8)))
        return data.subdata(in: head.upperBound..<data.endIndex)
    }
}

/// What is wrong with a download whose every four bytes name it and their place in it.
private func faultInNumbered(_ received: Data, _ download: Int) -> String? {
    let expected = (0..<262_144).map { (UInt32(download) << 18 | UInt32($0)).bigEndian }.withUnsafeBytes { Data($0) }
    guard received != expected else { return nil }
    let same = zip(received, expected).prefix { $0 == $1 }.count
    let found = [UInt8](received.dropFirst(same / 4 * 4).prefix(4))
    guard found.count == 4 else { return "download \(download) ended after \(received.count) bytes" }
    let word = found.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    return "download \(download) got \(received.count) bytes, wrong from \(same), which holds \(found): "
        + "read as a number, byte \((word & 0x3FFFF) * 4) of download \(word >> 18)"
}

/// A page on one port and its API on another, and a websocket left quiet while downloads run.
private func browseBusily(_ server: AccountServerClient, page: UInt16, api: UInt16) async throws {
    let browser = AccountBrowserTunnel(server: server)
    let started = try await browser.start()
    let proxy = (port: started.port,
                 authorization: Data("\(started.username):\(started.password)".utf8).base64EncodedString())
    #expect(try await get("/page", port: page, through: proxy) == Data("hello from /page".utf8))
    #expect(try await get("/data", port: api, through: proxy) == Data("api answered /data".utf8))

    try await proxied(proxy, to: api) { outbound, reader in
        try await outbound.write(ByteBuffer(string: "GET /socket HTTP/1.1\r\nHost: localhost:\(api)\r\n"
            + "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
            + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"))
        _ = try await received(through: "\r\n\r\n", &reader)
        let quiet = ContinuousClock.now.advanced(by: .seconds(30))
        var downloads = 0
        async let large = get("/big", port: page, through: proxy)
        while ContinuousClock.now < quiet {
            try await withThrowingTaskGroup(of: String?.self) { group in
                for download in downloads..<downloads + 40 {
                    group.addTask {
                        faultInNumbered(try await get("/numbered/\(download)", port: page, through: proxy), download)
                    }
                }
                for try await fault in group {
                    #expect(fault == nil)
                    downloads += 1
                }
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        let checksum = try await get("/big.sha256", port: page, through: proxy)
        let received50 = try await large
        #expect(received50.count == 50 * 1_048_576, "the large download got \(received50.count) bytes")
        let digest = SHA256.hash(data: received50).map { String(format: "%02x", $0) }.joined()
        #expect(digest == String(decoding: checksum, as: UTF8.self))
        let mask: [UInt8] = [1, 2, 3, 4]
        let masked = Array("later".utf8).enumerated().map { $0.element ^ mask[$0.offset % 4] }
        try await outbound.write(ByteBuffer(bytes: [0x81, 0x85] + mask + masked))
        _ = try await received(through: "echo:later", &reader)
        print("E2E browser passed: two ports, and a websocket quiet for 30 s beside one download of 50 MB, "
            + "checksum matched, and \(downloads) of 1 MB, 40 at once")
    }
    await browser.stop()
}

/// A shell a phone starts, naming neither a shell nor an environment, gets the account's login
/// shell with this server's integration. That is what lets it move, idle, to a newer build.
private func integratesAndMovesAnIdleShell(
    _ server: AccountServerClient, record: AccountLayout.Server, connection: AccountRelayConnection,
    folder: String, control: EndToEndControl
) async throws {
    let prompt = "\u{1b}]7339;prompt\u{7}"
    let session = try await server.launch(.init(directory: folder))
    let screen = try await EndToEndScreen.open(server.terminal(session: session))
    // A prompt drawn before this attached is in the picture of the screen only, so ask for another.
    // A terminal sends a return, not a newline, and only a return is seen to send the line.
    try await screen.type("\r")
    try await screen.wait(for: prompt)
    try await screen.type("echo zsh-$ZSH_VERSION-shell-$$-$PPID-end\r")
    let shell = try await screen.match(#"zsh-[0-9.]+-shell-([0-9]+-[0-9]+)-end"#)
    try await screen.wait(for: prompt, after: "-shell-\(shell)-end")

    let _: EndToEndEmpty = try await control.post("update-server", ["which": "second"])
    // Once for the new frontend, and again when the session has moved. Typing would keep it where
    // it is, so this only waits: the move needs the pane quiet for 30 s.
    try await screen.waitLong(for: "reattached 2", seconds: 120)
    let picture = await screen.between("reattached 1", and: "reattached 2")
    #expect(picture.contains("-shell-\(shell)-end"), "the screen did not move with it: \(picture.suffix(300))")
    try await screen.type("echo moved-$$-$PPID-end\r")
    let moved = try await screen.match(#"moved-([0-9]+-[0-9]+)-end"#)
    let (before, after) = (shell.split(separator: "-"), moved.split(separator: "-"))
    #expect(before.first != after.first && before.last != after.last, "it did not move: \(shell), \(moved)")
    #expect(try await server.sessions().filter { UUID(uuidString: $0.id) == session }.count == 1)

    // The moved shell has the integration too.
    try await screen.wait(for: prompt, after: "-\(moved)-end")
    try await server.stop(session: session)
    await screen.terminal.close()
    print("E2E zsh passed: a phone's shell reported its prompt and moved idle to a newer build with its screen "
        + "(\(shell) to \(moved))")
}

/// Nothing on the server's own computer has a hand in it: the session is launched and typed into
/// over the account, and the server saves the way back to the agent by itself.
private func resumesAnAgentStartedOverTheAccount(
    _ server: AccountServerClient, folder: String, control: EndToEndControl
) async throws {
    // A stand-in for the agent's program: it reports through the server's own hook, as the agent
    // does, and notes each time it is started and with what.
    let home = URL(fileURLWithPath: folder).deletingLastPathComponent().appendingPathComponent("home")
    let bin = home.appendingPathComponent("bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    let program = #"""
        #!/bin/sh
        id=e2e-agent-1
        for word in "$@"; do case "$word" in -*) ;; *) id=$word;; esac; done
        hook() {
          printf '{"session_id":"%s","cwd":"%s","hook_event_name":"%s"}' "$id" "$PWD" "$2" |
            /bin/sh "$MYTERM_RESOURCE_DIR/myterm-agent-hook" claude "$1"
        }
        echo "$id $*" >> "$HOME/agent-runs"
        hook ready SessionStart
        echo "agent is here"
        while read -r line; do
          hook working UserPromptSubmit
          echo "answered $line"
          hook finished Stop
        done
        """#
    let claude = bin.appendingPathComponent("claude")
    try Data((program + "\n").utf8).write(to: claude)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: claude.path)
    try Data("export PATH=\"$HOME/bin:$PATH\"\n".utf8).write(to: home.appendingPathComponent(".zshrc"))
    let runs = home.appendingPathComponent("agent-runs")
    func started() -> [String] {
        (try? String(contentsOf: runs, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
    }

    let session = try await server.launch(.init(directory: folder, shell: "/bin/zsh", environment: [
        "HOME": home.path, "PATH": bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
    ]))
    let screen = try await EndToEndScreen.open(server.terminal(session: session))
    try await screen.type("\r")
    try await screen.wait(for: "\u{1b}]7339;prompt\u{7}")
    // A real agent installed on this computer must never be started by a test.
    try await screen.type("echo found-$(command -v claude)-end\r")
    let found = try await screen.match(#"found-(/[^\r\n]*)-end"#)
    try #require(found.hasSuffix("/home/bin/claude"), "\(found) would have been started")
    try await screen.type("claude\r")
    try await screen.wait(for: "agent is here")
    func resumable() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        var seen: String?
        repeat {
            do {
                seen = try await server.sessions()
                    .first { UUID(uuidString: $0.id) == session }?.agentResume
            } catch {
                // The server is between two frontends.
            }
            if seen == "ready" { return }
            try await Task.sleep(for: .milliseconds(200))
        } while ContinuousClock.now < deadline
        throw EndToEndFailure(description: "the agent is not resumable: \(seen ?? "no report"), runs \(started())")
    }
    try await resumable()
    try await screen.type("hello\r")
    try await screen.wait(for: "answered hello")

    func startedAgain(_ times: Int, after what: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        while started().count < times + 1 {
            guard ContinuousClock.now < deadline else {
                throw EndToEndFailure(description: "not resumed after \(what): \(started())")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        try await resumable()
        // Long enough for a second start, if one were coming.
        try await Task.sleep(for: .seconds(3))
        let resumed = Array(started().dropFirst())
        #expect(resumed == Array(repeating: "e2e-agent-1 --resume e2e-agent-1", count: times),
                "after \(what): \(started())")
    }
    let _: EndToEndEmpty = try await control.post("update-server", ["which": "second"])
    try await startedAgain(1, after: "the move")
    let _: EndToEndEmpty = try await control.post("restart-server", ["which": "second", "whole": "yes"])
    try await startedAgain(2, after: "the restart")
    #expect(try await server.sessions().filter { UUID(uuidString: $0.id) == session }.count == 1)
    try await server.stop(session: session)
    await screen.terminal.close()
    print("E2E resume passed: an agent started over the account resumed once after moving to a newer build "
        + "and once after a restart, with the same session id")
}

private func measureUploads(_ server: AccountServerClient, _ sizes: [Int], folder: URL) async throws {
    let (images, imageBytes, fileBytes) = (sizes[0], sizes[1], sizes[2])
    func random(_ count: Int) -> Data {
        var bytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var generator = SystemRandomNumberGenerator()
        while bytes.count < count {
            withUnsafeBytes(of: generator.next()) { bytes.append(contentsOf: $0) }
        }
        return bytes.prefix(count)
    }
    func timed(_ what: String, _ bytes: Int, _ work: () async throws -> Void) async throws {
        let started = ContinuousClock.now
        try await work()
        let took = started.duration(to: .now).components
        let seconds = Double(took.seconds) + Double(took.attoseconds) / 1e18
        print("E2E bench \(what): \(bytes) bytes in \(String(format: "%.1f", seconds)) s, "
            + "\(Int(Double(bytes) / seconds / 1024)) KiB/s")
    }
    if images > 0 {
        let pictures = (0..<images).map { _ in random(imageBytes) }
        var paths: [Int: String] = [:]
        try await timed("\(images) images at once", images * imageBytes) {
            try await withThrowingTaskGroup(of: (Int, String).self) { group in
                for (index, picture) in pictures.enumerated() {
                    group.addTask { (index, try await server.uploadImage(picture)) }
                }
                for try await (index, path) in group { paths[index] = path }
            }
        }
        for (index, picture) in pictures.enumerated() {
            #expect(try Data(contentsOf: URL(fileURLWithPath: try #require(paths[index]))) == picture)
        }
    }
    if fileBytes > 0 {
        let contents = random(fileBytes)
        let url = folder.appendingPathComponent("bench.bin")
        try contents.write(to: url)
        var path = ""
        try await timed("one file", fileBytes) {
            path = try await server.uploadFile(url, name: "bench.bin")
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == contents)
    }
}

struct EndToEndFailure: Error, CustomStringConvertible {
    let description: String
}

/// The harness's plain-http side: the Worker, plus what a person would do.
struct EndToEndControl: Sendable {
    let base: URL

    init(_ address: String) throws {
        guard let base = URL(string: address) else { throw EndToEndFailure(description: "bad address") }
        self.base = base
    }

    func get<Reply: Decodable>(_ name: String) async throws -> Reply {
        try await send(name, body: nil)
    }

    func post<Reply: Decodable>(_ name: String, _ body: [String: String] = [:]) async throws -> Reply {
        try await send(name, body: try JSONEncoder().encode(body))
    }

    private func send<Reply: Decodable>(_ name: String, body: Data?) async throws -> Reply {
        var request = URLRequest(url: base.appendingPathComponent("test/\(name)"), timeoutInterval: 120)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw EndToEndFailure(description: "\(name): \(String(decoding: data, as: UTF8.self))")
        }
        return try JSONDecoder().decode(Reply.self, from: data)
    }
}

/// One approved device, holding what the companion app holds after approval.
struct EndToEndDevice: Sendable {
    let account: CloudflareRelayAccount
    let endpointKey: CloudflareRelayEndpointKey
    let client: CloudflareRelayClient
    let connection: AccountRelayConnection
    let server: AccountServerClient

    static func approve(_ client: CloudflareRelayClient, relay: RelayEndpoint, control: EndToEndControl,
                        server: AccountLayout.Server,
                        approving: (@Sendable (_ requestID: String, _ code: String) async throws -> Void)? = nil
    ) async throws -> EndToEndDevice {
        struct SignedIn: Decodable { let callback: URL }
        struct Approved: Decodable { let device: String }
        guard let redirect = URL(string: "myterm-companion://auth/callback") else {
            throw EndToEndFailure(description: "bad redirect")
        }
        let attempt = try SignInAttempt(relay: relay, redirectURI: redirect)
        let address = try attempt.loginURL(deviceName: "End to end", deviceKind: "client")
        let signedIn: SignedIn = try await control.post("signin", ["url": address.absoluteString])
        let session = try await client.exchange(attempt: attempt, callback: signedIn.callback)
        let signingKey = Curve25519.Signing.PrivateKey()
        let rendezvous = try CloudflareApprovalRendezvous(relay: client, applicant: session,
            signingKey: signingKey, agreementKey: P256.KeyAgreement.PrivateKey())
        try await rendezvous.publishApplicant()
        let (requestID, code) = (rendezvous.rendezvousID, rendezvous.approvalCode.digits)
        async let approval: Void = {
            if let approving {
                try await approving(requestID, code)
            } else {
                let _: Approved = try await control.post("approve", ["requestID": requestID, "code": code])
            }
        }()
        let secrets = EndToEndSecrets()
        async let completed: EnrollmentAccountBinding = {
            let approved = try await rendezvous.authenticate()
            let binding = try await rendezvous.completeAsApplicant(secrets: secrets)
            guard binding.anchor == approved.accountAnchor else { throw RemoteError.wrongPeer }
            return binding
        }()
        let (_, binding) = try await (approval, completed)
        #expect(try await rendezvous.preparedServerEndpointID == server.id)

        let account = try CloudflareRelayAccount(id: session.accountId, anchor: binding.anchor)
        let endpointKey = try CloudflareRelayEndpointKey(rawRepresentation: signingKey.rawRepresentation)
        // Which server to ask first comes from the account, as the phone finds it, not from `server`.
        let members = try await EnrollmentMembershipStore(secrets: secrets, binding: binding,
                                                          pinnedAnchor: binding.anchor).servers()
        let member = try #require(try members.first {
            try $0.membership == .canonical && $0.request.server.id == server.id
        })
        let encoded = try JSONDecoder().decode(String.self, from: JSONEncoder().encode(member.request.server))
        let found = AccountLayout.Server(
            id: server.id, name: member.request.name, platform: "",
            signingKey: encoded.replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: ""))
        #expect(found.signingKey == server.signingKey)
        let bridge = control.base
        let connection = AccountRelayConnection(endpointKey: endpointKey, makeSocket: {
            (EndToEndSocket(client: client, account: account, key: endpointKey, bridge: bridge), {})
        })
        return EndToEndDevice(account: account, endpointKey: endpointKey, client: client,
                              connection: connection,
                              server: try AccountServerClient(connection: connection, server: found,
                                                              endpointKey: endpointKey))
    }

    func store(cache: URL) -> AccountLayoutStore {
        let server = server
        return AccountLayoutStore(account: account, endpointKey: endpointKey, relay: client,
                                  key: { try await server.layoutKey() }, cache: cache)
    }
}

/// The real socket, reading a plain websocket to the local Worker instead of a secure one.
actor EndToEndSocket: AccountRelaySocket {
    private let client: CloudflareRelayClient
    private let account: CloudflareRelayAccount
    private let key: CloudflareRelayEndpointKey
    private let bridge: URL
    private let socket: CloudflareRelaySocket
    private let session = URLSession(configuration: .ephemeral)

    init(client: CloudflareRelayClient, account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
         bridge: URL) {
        self.client = client
        self.account = account
        self.key = key
        self.bridge = bridge
        socket = CloudflareRelaySocket(client: client, account: account, key: key)
    }

    func connect() async throws -> AsyncThrowingStream<CloudflareRelayEvent, Error> {
        let ticket = try await client.connectTicket(account: account, key: key)
        var components = URLComponents(url: bridge.appendingPathComponent(
            "v1/accounts/\(account.id.uuidString.lowercased())/socket"), resolvingAgainstBaseURL: false)
        components?.scheme = "ws"
        components?.queryItems = [URLQueryItem(name: "flow", value: "1")]
        guard let url = components?.url else { throw RemoteError.invalidEndpoint }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(ticket.ticket)", forHTTPHeaderField: "Authorization")
        return await socket.listen(on: CloudflareRelaySocket.makeWebSocketTask(session: session, request: request),
                                   attempt: UUID())
    }

    func send(destination: String, ciphertext: Data) async throws {
        try await socket.send(destination: destination, ciphertext: ciphertext)
    }

    func send(destination: String, ciphertexts: [Data]) async throws {
        try await socket.send(destination: destination, ciphertexts: ciphertexts)
    }

    func acknowledge(_ receipt: String) async throws { try await socket.acknowledge(receipt) }
    func disconnect() async { await socket.disconnect() }
}

/// The lines of a screen checkpoint as text.
private func endToEndScreenText(_ checkpoint: Data) throws -> String {
    struct Checkpoint: Decodable {
        struct State: Decodable {
            let alternateActive: Bool
            let normal, alternate: Screen
        }
        struct Screen: Decodable { let lines: [Line] }
        struct Line: Decodable {
            let cells: Data
            let wrapped: Bool
        }
        let state: State
    }
    let state = try JSONDecoder().decode(Checkpoint.self, from: checkpoint).state
    var text = ""
    for line in (state.alternateActive ? state.alternate : state.normal).lines {
        var packed = [UInt8](line.cells)[...]
        // Column, count, attribute, width and length, then the text of a run of like cells.
        while packed.count >= 13 {
            let header = Array(packed.prefix(13))
            let count = Int(header[2]) << 8 | Int(header[3])
            let length = header[9..<13].reduce(0) { $0 << 8 | Int($1) }
            packed = packed.dropFirst(13)
            guard packed.count >= length else { throw EndToEndFailure(description: "a damaged checkpoint") }
            text += String(repeating: String(decoding: packed.prefix(length), as: UTF8.self), count: count)
            packed = packed.dropFirst(length)
        }
        if !line.wrapped { text += "\n" }
    }
    return text
}

/// A terminal being read, with everything it has shown so far.
actor EndToEndScreen {
    nonisolated let terminal: AccountTerminal
    private var text = ""
    private var controlled = false
    private var ending: String?
    private var lost: String?
    private var reader: Task<Void, Never>?
    private var attachments = 0
    /// The screen as the latest attach gave it, scrollback included.
    private(set) var shown = ""

    private init(terminal: AccountTerminal) { self.terminal = terminal }

    static func open(_ terminal: AccountTerminal) async throws -> EndToEndScreen {
        let screen = EndToEndScreen(terminal: terminal)
        await screen.read()
        return screen
    }

    private func read() {
        reader = Task {
            for await event in terminal.events {
                switch event {
                case .attached(let attachment):
                    append(attachment.checkpoint ?? Data())
                    // The checkpoint keeps the screen's cells encoded, so what it shows is read out of it.
                    do {
                        shown = try attachment.checkpoint.map(endToEndScreenText) ?? ""
                        text += shown
                    } catch { lost = "checkpoint: \(error)" }
                    if attachments > 0 { text += "reattached \(attachments)" }
                    attachments += 1
                    do {
                        if let sequence = attachment.checkpointSequence {
                            try await terminal.acknowledgeCheckpoint(sequence)
                        }
                        try await terminal.setControl(true)
                    } catch { lost = "attach: \(error)" }
                case .output(let data): append(data)
                case .control(_, let rejected): controlled = !rejected
                case .geometry: break
                case .reconnecting(let reason):
                    controlled = false
                    lost = reason
                case .ended(let reason): ending = reason
                }
            }
        }
    }

    private func append(_ data: Data) { text += String(decoding: data, as: UTF8.self) }

    private func until(_ what: String, _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !done() {
            guard ContinuousClock.now < deadline else {
                throw EndToEndFailure(description: "no \(what); lost=\(lost ?? "nothing"), "
                    + "ended=\(ending ?? "no"), screen=\(text.suffix(600))")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func type(_ line: String) async throws {
        try await until("control of the terminal") { controlled }
        try await terminal.sendInput(Data(line.utf8))
    }

    func wait(for expected: String) async throws {
        try await until("\(expected)") { text.contains(expected) }
    }

    func run(_ line: String, expecting: String) async throws {
        try await type(line)
        try await wait(for: expecting)
    }

    /// The first group of `pattern`, once something on the screen matches it.
    func match(_ pattern: String) async throws -> String {
        let expression = try NSRegularExpression(pattern: pattern)
        var found: String?
        try await until(pattern) {
            let whole = NSRange(text.startIndex..., in: text)
            if let match = expression.firstMatch(in: text, range: whole),
               let range = Range(match.range(at: 1), in: text) {
                found = String(text[range])
            }
            return found != nil
        }
        return found ?? ""
    }

    func waitLong(for expected: String, seconds: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !text.contains(expected) {
            guard ContinuousClock.now < deadline else {
                throw EndToEndFailure(description: "no \(expected) in \(seconds) s; lost=\(lost ?? "nothing"), "
                    + "screen=\(text.suffix(600))")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Waits until `expected` has appeared somewhere after the first `marker`.
    func wait(for expected: String, after marker: String) async throws {
        try await until("\(expected) after \(marker)") {
            text.range(of: marker).map { text[$0.upperBound...].contains(expected) } ?? false
        }
    }

    func between(_ first: String, and second: String) -> String {
        guard let from = text.range(of: first), let to = text.range(of: second),
              from.upperBound <= to.lowerBound else { return "" }
        return String(text[from.upperBound..<to.lowerBound])
    }

    func count(_ needle: String) -> Int { text.components(separatedBy: needle).count - 1 }

    func waitForEnd() async throws -> String {
        try await until("end of the session") { ending != nil }
        return ending ?? ""
    }
}

final class EndToEndSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { lock.withLock { _ = values.removeValue(forKey: account) } }
}

/// Sends the relay's https requests to the harness, which hands them to the Worker.
final class EndToEndRelayProtocol: URLProtocol, @unchecked Sendable {
    final class Bridge: @unchecked Sendable {
        private let lock = NSLock()
        private var url: URL?
        func set(_ url: URL) { lock.withLock { self.url = url } }
        func get() -> URL? { lock.withLock { url } }
    }

    static let bridge = Bridge()
    private static let localSession = URLSession(configuration: .ephemeral)
    private let lock = NSLock()
    private var pending: URLSessionDataTask?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let base = Self.bridge.get(), let original = request.url,
                  let local = URL(string: base.absoluteString + original.path) else { throw URLError(.badURL) }
            var forwarded = URLRequest(url: local, timeoutInterval: request.timeoutInterval)
            forwarded.httpMethod = request.httpMethod
            forwarded.httpBody = try Self.body(of: request)
            for header in ["Content-Type", "Authorization", "MyTerm-Nonce", "MyTerm-Signature"] {
                forwarded.setValue(request.value(forHTTPHeaderField: header), forHTTPHeaderField: header)
            }
            let task = Self.localSession.dataTask(with: forwarded) { [weak self] data, response, error in
                guard let self else { return }
                guard let data, let response = response as? HTTPURLResponse,
                      let restored = HTTPURLResponse(url: original, statusCode: response.statusCode,
                                                     httpVersion: nil, headerFields: nil) else {
                    client?.urlProtocol(self, didFailWithError: error ?? URLError(.badServerResponse))
                    return
                }
                client?.urlProtocol(self, didReceive: restored, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
            lock.withLock { pending = task }
            task.resume()
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        lock.withLock {
            pending?.cancel()
            pending = nil
        }
    }

    private static func body(of request: URLRequest) throws -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { return body }
            body.append(contentsOf: buffer[0..<count])
        }
    }
}

struct AccountEndToEndOfflineTests {
    @Test(.enabled(if: controlAddress != nil), .timeLimit(.minutes(8)))
    func accountEndToEnd() async throws {
        let control = try EndToEndControl(try #require(controlAddress))
        let world: EndToEndWorld = try await control.get("world")
        let relay = try RelayEndpoint(try #require(URL(string: world.relayOrigin)))
        EndToEndRelayProtocol.bridge.set(control.base)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EndToEndRelayProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = CloudflareRelayClient(relay: relay, session: session)
        let folder = URL(fileURLWithPath: world.folder, isDirectory: true)

        let server = AccountLayout.Server(id: world.server.id, name: "First server", platform: "macos",
                                          signingKey: world.server.signingKey)

        // a. Approval by code, then the layout key over a lane.
        // The Worker says whether it can carry this at all, which the phone asks before signing in.
        #expect(try await client.supportsNativeRelay())
        let first = try await EndToEndDevice.approve(client, relay: relay, control: control, server: server)
        let key = try #require(try await first.server.layoutKey())
        #expect(try await first.server.isSupported())
        print("E2E a passed: enrolled, approved by code, layout key generation \(key.generation)")

        // "images,bytes each,file bytes": only measure how long uploads take.
        if let bench = ProcessInfo.processInfo.environment["E2E_BENCH"] {
            try await measureUploads(first.server, bench.split(separator: ",").compactMap { Int($0) }, folder: folder)
            await first.connection.close()
            print("E2E complete")
            return
        }

        // Only the busy browsing, this many times over.
        if let rounds = ProcessInfo.processInfo.environment["E2E_BROWSE"].flatMap(Int.init) {
            for _ in 0..<rounds {
                try await browseBusily(first.server, page: world.localHTTPPort, api: world.localAPIPort)
            }
            await first.connection.close()
            print("E2E complete")
            return
        }

        // b. First write, a second client reading it, and a clash that merges.
        let second = try await EndToEndDevice.approve(client, relay: relay, control: control, server: server)
        #expect(try await second.server.layoutKey() == key)
        let firstStore = first.store(cache: folder.appendingPathComponent("first.json"))
        let secondStore = second.store(cache: folder.appendingPathComponent("second.json"))
        // The server puts itself in the account's layout; no device writes it there.
        try await eventually("the stored layout names the first server") {
            try await firstStore.refresh()
            return await firstStore.current?.servers.map(\.id) == [world.server.id]
        }
        try await firstStore.edit { $0.folders.append(.init(id: "one", title: "From the first")) }
        try await firstStore.refresh()
        let written = await firstStore.revision
        #expect(written > 0)
        try await secondStore.refresh()
        #expect(await secondStore.current?.folders.map(\.id) == ["one"])
        try await firstStore.edit { $0.folders.append(.init(id: "two", title: "Also the first", order: 1)) }
        try await firstStore.refresh()
        // The second has not read that write, so its own is refused and has to merge.
        try await secondStore.edit { $0.folders.append(.init(id: "three", title: "From the second", order: 2)) }
        try await secondStore.refresh()
        try await firstStore.refresh()
        let merged = await firstStore.current?.folders.map(\.id).sorted()
        #expect(merged == ["one", "three", "two"])
        #expect(await secondStore.current?.folders.map(\.id).sorted() == merged)
        #expect(await firstStore.revision > written)
        print("E2E b passed: write, second client read, clash merged at revision \(await firstStore.revision)")

        // A conversation the earlier release's host holds. That host leaves after a minute with
        // nothing running, and an idle conversation moves by itself, so this has to come early.
        if let old = world.oldConversation {
            let chat = try await EndToEndConversation.open(first.server, name: "Old host")
            #expect(try await chat.count(listed: old) == 1)
            try await chat.subscribe(old)
            try await chat.wait(for: "made by the earlier release")
            let sent = try await Attachments.upload(to: first.server, images: 1, conversation: old, folder: folder)
            let mark = await chat.mark()
            // The send moves it first if it has not moved yet, so the image arrives as one.
            try await chat.send(old, sent.text("an image for the old one"), images: sent.images)
            for line in sent.readings { try await chat.wait(for: line, after: mark) }
            #expect(try await chat.count(listed: old) == 1)
            await chat.close()
            print("E2E old host passed: a conversation of an earlier release's host is listed once, keeps its "
                + "first message and takes an image as an image and a file")
        }

        // The periodic refresh runs beside the steps below, which leave the stored layout alone.
        async let periodic: Void = refreshesByItself(first: first, second: second, folder: folder)

        // A shell the earlier release started before this one was ever up is still its owner's, and
        // can be worked with over the relay.
        var oldScreen: EndToEndScreen?
        if let old = world.oldShell, let owner = world.ownerPid {
            let screen = try await EndToEndScreen.open(first.server.terminal(session: old.session))
            try await screen.type("echo old-$$-$PPID-end\n")
            #expect(try await screen.match("old-([0-9]+-[0-9]+)-end") == "\(old.pid)-\(owner)")
            try await screen.terminal.resize(columns: 101, rows: 31, cellWidth: 9, cellHeight: 16)
            try await screen.type("stty size\n")
            try await screen.wait(for: "31 101")
            oldScreen = screen
        }

        // c. Two shells at once, typing into one, stopping one.
        let one = try await first.server.launch(.init(shell: "/bin/sh"))
        let oneScreen = try await EndToEndScreen.open(first.server.terminal(session: one))
        try await oneScreen.type("echo typed-$((6*7))\n")
        try await oneScreen.wait(for: "typed-42")
        let two = try await first.server.launch(.init(shell: "/bin/sh"))
        let twoScreen = try await EndToEndScreen.open(first.server.terminal(session: two))
        try await twoScreen.type("echo other-$((8*8))\n")
        try await twoScreen.wait(for: "other-64")
        // Beside an earlier release's owner, new shells go to one of this release's, and it stays one.
        func onlyOwners() async throws -> Int32? {
            guard let earlier = world.ownerPid else { return nil }
            let running: EndToEndOwners = try await control.post("owners")
            #expect(running.earlier == [earlier], "the earlier owner: \(running.earlier)")
            #expect(running.current.count == 1, "owners of this release: \(running.current)")
            return running.current.first
        }
        let newOwner = try await onlyOwners()
        func servedByTheNewOwner(_ screen: EndToEndScreen, _ tag: String) async throws {
            guard let newOwner else { return }
            try await screen.type("echo \(tag)-$PPID-end\n")
            #expect(Int32(try await screen.match("\(tag)-([0-9]+)-end")) == newOwner, "\(tag)")
        }
        /// One list holding both owners' sessions, each once.
        func listedOnce(_ sessions: [UUID]) async throws {
            let listed = try await first.server.sessions().compactMap { UUID(uuidString: $0.id) }
            for session in sessions {
                #expect(listed.filter { $0 == session }.count == 1, "\(session) in \(listed)")
            }
        }
        try await servedByTheNewOwner(oneScreen, "parent1")
        try await servedByTheNewOwner(twoScreen, "parent2")
        if let old = world.oldShell { try await listedOnce([old.session, one, two]) }
        try await oneScreen.type("echo still-$((9*9))\n")
        try await oneScreen.wait(for: "still-81")
        #expect(try await first.server.sessionIDs().isSuperset(of: [one, two]))
        try await first.server.stop(session: two)
        let ending = try await twoScreen.waitForEnd()
        let left = try await first.server.sessionIDs()
        #expect(left.contains(one) && !left.contains(two))
        print("E2E c passed: two shells, input and output, one stopped (\(ending))")

        // d. The server's frontend is killed: the lane comes back and the shell is the same process.
        try await oneScreen.type("echo pid-$$\n")
        let shell = try await oneScreen.match(#"pid-([0-9]+)"#)
        let changes = try await EndToEndConversation.open(second.server, name: "Watcher")
        let before: EndToEndEmpty = try await control.post("restart-server", ["which": "first"])
        _ = before
        try await oneScreen.wait(for: "reattached 1")
        try await changes.reconnected(after: 1)
        try await oneScreen.type("echo again-$$\n")
        let after = try await oneScreen.match(#"again-([0-9]+)"#)
        #expect(after == shell)
        try await servedByTheNewOwner(oneScreen, "parent3")
        // The restarted frontend found both owners again and started no third.
        #expect(try await onlyOwners() == newOwner)
        if let old = world.oldShell, let owner = world.ownerPid, let screen = oldScreen {
            try await screen.type("echo back-$$-$PPID-end\n")
            #expect(try await screen.match("back-([0-9]+-[0-9]+)-end") == "\(old.pid)-\(owner)")
            try await listedOnce([old.session, one])
            try await first.server.stop(session: old.session)
            _ = try await screen.waitForEnd()
            #expect(try await !first.server.sessionIDs().contains(old.session))
            await screen.terminal.close()
            print("E2E owner passed unless a failure is recorded above: the earlier owner's shell \(old.pid) "
                + "kept its parent, and new shells went to one new owner")
        }
        await changes.close()
        print("E2E d passed: both lanes came back after the frontend was killed, same shell \(shell)")

        // Runs beside the steps below: this server is not restarted again.
        async let browsing: Void = browseBusily(first.server, page: world.localHTTPPort, api: world.localAPIPort)

        // A second server joins the account.
        let other: EndToEndServer = try await control.post("join")
        // A device with no copy of its own finds both in what is stored.
        let newcomer = first.store(cache: folder.appendingPathComponent("newcomer.json"))
        try await eventually("the stored layout names both servers") {
            try await newcomer.refresh()
            return await newcomer.current?.servers.map(\.id).sorted() == [world.server.id, other.id].sorted()
        }
        let otherRecord = try #require(await newcomer.current?.servers.first { $0.id == other.id })
        #expect(otherRecord.signingKey == other.signingKey && otherRecord.name == other.name)
        await newcomer.close()
        let remote = try AccountServerClient(connection: first.connection, server: otherRecord,
                                             endpointKey: first.endpointKey)
        // It learns of the devices already approved from the account.
        try await eventually("the second server admits this device") {
            try await remote.layoutKey() == key
        }

        // f. Both servers at once.
        let far = try await remote.launch(.init(directory: other.folder, shell: "/bin/sh"))
        let farScreen = try await EndToEndScreen.open(remote.terminal(session: far))
        async let near: Void = oneScreen.run("echo near-$((3*3))\n", expecting: "near-9")
        async let distant: Void = farScreen.run("echo far-$((4*4))\n", expecting: "far-16")
        _ = try await (near, distant)
        #expect(try await !first.server.sessionIDs().contains(far))
        #expect(try await remote.sessionIDs() == [far])
        print("E2E f passed: two servers on one account used at once, terminals on both")

        // e. On the second server: conversation, browser, files.
        let chat = try await EndToEndConversation.open(remote, name: "End to end")
        let usable = await chat.usable
        #expect(usable.isSuperset(of: ["images", "uploadedImages"]), "the phone would send images as text: \(usable)")
        let conversation = try await chat.create(folder: other.folder)
        #expect(try await chat.list().contains(conversation))
        try await chat.send(conversation, "please ask permission")
        let prompt = try await chat.prompt()
        try await chat.answer(conversation, prompt: prompt, choice: "allow")
        try await chat.wait(for: "You said: please ask permission")
        print("E2E e1 passed: conversation listed, started and its question answered on the second server")

        try await browse(remote, port: world.localHTTPPort)
        print("E2E e2 passed: HTTP and a websocket through the browser proxy to the second server")

        let note = URL(fileURLWithPath: other.folder).appendingPathComponent("note.txt")
        try Data("a real file".utf8).write(to: note)
        let chunk = try await remote.readFile(path: note.path, offset: 0, length: 1_024)
        #expect(chunk.data == Data("a real file".utf8) && chunk.size == 11)
        print("E2E e3 passed: READ_FILE of a real file on the second server")

        let attachments = try await Attachments.upload(to: remote, images: 4, conversation: conversation, folder: folder)
        let before1 = await chat.mark()
        try await chat.send(conversation, attachments.text("five things"), images: attachments.images)
        for line in attachments.readings { try await chat.wait(for: line, after: before1) }
        let restarted: EndToEndEmpty = try await control.post("restart-server", ["which": "second", "whole": "yes"])
        _ = restarted
        try await chat.reconnected(after: 1)
        try await chat.subscribe(conversation)
        let before2 = await chat.mark()
        try await chat.send(conversation, "and again")
        for line in attachments.readings { try await chat.wait(for: line, after: before2) }
        await chat.close()
        print("E2E e4 passed: 4 images and 1 file read by the agent, and again after the server restarted")

        // Turned off by the owner, conversations stay off through another join and a restart.
        struct Conversations: Decodable, Sendable { let host: Bool; let marker: Bool }
        let off: Conversations = try await control.post("rejoin-conversations-off")
        #expect(!off.host && !off.marker, "conversations came back by themselves")
        print("E2E off passed: conversations turned off stayed off after joining again and restarting")

        try await integratesAndMovesAnIdleShell(remote, record: otherRecord, connection: first.connection,
                                                folder: other.folder, control: control)
        try await resumesAnAgentStartedOverTheAccount(remote, folder: other.folder, control: control)

        try await periodic
        try await browsing
        try await browsesThroughVirtualNames(first.server, world: world, control: control)
        try await movesBytesOverTheRelay(first.server, world: world)
        try await servedByTheNewOwner(oneScreen, "parent4")

        // g. A removed device is refused.
        let removed: EndToEndEmpty = try await control.post("remove-device",
                                                            ["endpoint": second.endpointKey.endpointID])
        _ = removed
        let removedRemote = try AccountServerClient(connection: second.connection, server: otherRecord,
                                                    endpointKey: second.endpointKey)
        for (name, client) in [("first", second.server), ("second", removedRemote)] {
            try await eventually("the \(name) server refuses the removed device") {
                do {
                    _ = try await client.sessions()
                    return false
                } catch {
                    return true
                }
            }
        }
        #expect(try await first.server.sessionIDs().contains(one))
        print("E2E g passed: a removed device is refused by both servers, another still works")
        try await servedByTheNewOwner(oneScreen, "parent5")

        // Removing that device replaced the layout key.
        let rotated = try #require(try await first.server.layoutKey())
        #expect(rotated.generation == key.generation + 1)
        try await eventually("the second server has the new key") { try await remote.layoutKey() == rotated }
        // With no cache this store holds only the new key, so it has to ask for the old one to read.
        let server1 = first.server
        let fresh = AccountLayoutStore(account: first.account, endpointKey: first.endpointKey, relay: first.client,
                                       key: { try await server1.layoutKey() },
                                       cache: folder.appendingPathComponent("rotated.json"),
                                       keyForGeneration: { try await server1.layoutKey(generation: $0) })
        try await fresh.refresh()
        try await fresh.edit { $0.folders.append(.init(id: "after", title: "After the removal", order: 9)) }
        try await fresh.refresh()
        #expect(await fresh.status == .synced)
        let stored = try await first.client.readCurrentState(account: first.account, key: first.endpointKey)
        #expect(try AccountLayoutSeal.header(of: stored.ciphertext).generation == rotated.generation)
        // A device that reads it through the second server's key sees the same.
        let throughSecond = AccountLayoutStore(account: first.account, endpointKey: first.endpointKey,
                                               relay: first.client, key: { try await remote.layoutKey() },
                                               cache: folder.appendingPathComponent("through-second.json"))
        try await throughSecond.refresh()
        #expect(await throughSecond.current?.folders.map(\.id).contains("after") == true)
        #expect(await throughSecond.current?.folders.map(\.id).contains("one") == true)
        await fresh.close()
        await throughSecond.close()
        print("E2E rotation passed: key generation \(rotated.generation), old copy read and resealed, second server has it")

        await farScreen.terminal.close()
        await oneScreen.terminal.close()
        await first.connection.close()
        await second.connection.close()
        print("E2E complete")
    }
}
#endif
