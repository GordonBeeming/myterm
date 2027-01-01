import CryptoKit
import Foundation
import MyTermCore
@testable import MyTermPlatform
import MyTermRemote
import Network
import WebKit
import XCTest
@testable import MyTerm

@MainActor
final class RemoteBrowserAddressTests: XCTestCase {
    private let scope = UUID()

    func testWhatOnlyTheServerCanReach() {
        for host in ["localhost", "app.localhost", "127.0.0.1", "127.1", "0x7f.0.0.1", "::1", "[::1]",
                     "10.0.0.4", "192.168.1.9", "fd00::2", "buildbox", "nas.local", "db.internal"] {
            XCTAssertTrue(RemoteLoopback.isOnServer(host), host)
        }
        for host in ["example.com", "www.google.com", RemoteLoopback.virtualHost(for: "localhost", scope: UUID())] {
            XCTAssertFalse(RemoteLoopback.isOnServer(host), host)
        }
    }

    private static let network: RemoteNameResolver = { host in
        host == "nas.corp.example" ? [Data([10, 1, 2, 3])] : [Data([93, 184, 216, 34])]
    }

    private func assertRefused(
        _ load: () async throws -> URL, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await load()
            XCTFail("it was let through", file: file, line: line)
        } catch {}
    }

    /// A name only private DNS answers is the server's, and keeps its name for TLS and `Host`.
    func testAPrivateDNSNameGoesThroughTheServerUnderItsOwnName() async throws {
        let route = RemoteBrowserRoute(identifier: UUID())
        let addressing = RemoteBrowserAddressing(
            route: route, files: RemoteFileSchemeHandler { _, _ in .init { $0.finish(throwing: RemoteError.offline) } },
            scopeID: scope, resolve: Self.network, client: { throw RemoteError.offline }, release: {})
        let wiki = try XCTUnwrap(URL(string: "https://nas.corp.example/wiki"))
        let public_ = try XCTUnwrap(URL(string: "https://example.com/"))

        await assertRefused { try await addressing.loadable(wiki, from: public_, inFrame: false) }
        XCTAssertEqual(route.proxiedNames, [])
        let typed = try await addressing.loadable(wiki, from: nil, inFrame: false)
        XCTAssertEqual(typed, wiki)
        XCTAssertEqual(route.proxiedNames, ["nas.corp.example"])
    }

    /// The proxy is the store's, so a name one tab may reach is barred to the other tabs' public pages.
    func testEveryTabOfAStoreIsToldOfANameOneOfThemReaches() async throws {
        let route = RemoteBrowserRoute(identifier: UUID())
        func tab() -> RemoteBrowserAddressing {
            RemoteBrowserAddressing(
                route: route, files: RemoteFileSchemeHandler { _, _ in .init { $0.finish(throwing: RemoteError.offline) } },
                scopeID: scope, resolve: Self.network, client: { throw RemoteError.offline }, release: {})
        }
        let first = tab(), second = tab()
        let views = [WKWebView(), WKWebView()]
        // The rules go in before the server is reached for, which here fails.
        for (addressing, view) in zip([first, second], views) {
            do { try await addressing.prepare(view) } catch RemoteError.offline {}
        }
        XCTAssertEqual(second.installed, [])

        _ = try await first.loadable(try XCTUnwrap(URL(string: "https://nas.corp.example/")), from: nil, inFrame: false)

        XCTAssertEqual(second.installed, ["nas.corp.example"])
    }

    func testAPublicPageCannotSendATabToTheServersNetwork() async throws {
        let route = RemoteBrowserRoute(identifier: UUID())
        let addressing = RemoteBrowserAddressing(
            route: route, files: RemoteFileSchemeHandler { _, _ in .init { $0.finish(throwing: RemoteError.offline) } },
            scopeID: scope, resolve: Self.network, client: { throw RemoteError.offline }, release: {})
        let local = try XCTUnwrap(URL(string: "http://localhost:3000/callback?code=1"))
        let public_ = try XCTUnwrap(URL(string: "https://example.com/"))
        await assertRefused { try await addressing.loadable(local, from: public_, inFrame: false) }
        let typed = try await addressing.loadable(local, from: nil, inFrame: false)
        XCTAssertEqual(typed.host(), RemoteLoopback.virtualHost(for: "localhost", scope: scope))
        XCTAssertEqual(typed.port, 3000)
        XCTAssertEqual(typed.query(), "code=1")
        XCTAssertEqual(addressing.shown(typed), local)
        for host in ["localhost", "127.0.0.1", "::1", "nas.local", "10.1.2.3", String(repeating: "long", count: 20)] {
            XCTAssertEqual(RemoteLoopback.realHost(RemoteLoopback.virtualHost(for: host, scope: scope)), host)
        }
        // A sign-in elsewhere may send the tab back where it has been.
        let reachedlocal = try await addressing.loadable(local, from: public_, inFrame: false)
        XCTAssertEqual(reachedlocal, typed)
        // Nobody chose to go where a frame goes, so there only the server's own pages may ask.
        await assertRefused { try await addressing.loadable(local, from: public_, inFrame: true) }
        let framed = try await addressing.loadable(local, from: local, inFrame: true)
        XCTAssertEqual(framed, typed)
        let reachedpublic_ = try await addressing.loadable(public_, from: local, inFrame: false)
        XCTAssertEqual(reachedpublic_, public_)
        let file = URL(fileURLWithPath: "/srv/page.html")
        await assertRefused { try await addressing.loadable(file, from: public_, inFrame: false) }
        let served = try await addressing.loadable(file, from: nil, inFrame: false)
        XCTAssertEqual(addressing.shown(served).path, file.path)
    }

    func testAPathIsMadeWholeWithThePanesFolder() throws {
        XCTAssertEqual(try RemoteFiles.absolutePath("src/a.rs", relativeTo: "/srv/app"), "/srv/app/src/a.rs")
        XCTAssertEqual(RemoteFiles.requestPath(try RemoteFiles.absolutePath("~/a.txt", relativeTo: nil)), "~/a.txt")
        XCTAssertThrowsError(try RemoteFiles.absolutePath("a.txt", relativeTo: nil))
    }
}

/// Against a real server, over its socket. Set TEST_ACCOUNT_SERVER to the server's test program:
/// `cargo test --no-run --bin myterm-server` names it.
@MainActor
final class RemoteBrowserServerTests: XCTestCase {
    private var server: Process!
    private var input: Pipe!
    private var folder: URL!
    private var socket: String!
    private var web: LocalHTTPServer!
    private var profiles: [BrowserDataProfile] = []

    override func setUp() async throws {
        guard let program = ProcessInfo.processInfo.environment["TEST_ACCOUNT_SERVER"] else {
            throw XCTSkip("TEST_ACCOUNT_SERVER is not set")
        }
        // Short, as a socket's path has to be.
        folder = URL(fileURLWithPath: "/tmp/mtrb-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        socket = folder.appendingPathComponent("s").path
        server = Process()
        server.executableURL = URL(fileURLWithPath: program)
        server.arguments = ["--exact", "--ignored",
                            "tests::relay_session_tests::serves_account_requests_for_swift_tests"]
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("MYTERM") }
        environment["MYTERM_SWIFT_ACCOUNT_SOCKET"] = socket
        server.environment = environment
        input = Pipe()
        server.standardInput = input
        try server.run()
        let deadline = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: socket) {
            guard server.isRunning, Date() < deadline else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "the server did not start"])
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        web = try await LocalHTTPServer()
    }

    override func tearDown() async throws {
        web?.stop()
        if let server {
            try input.fileHandleForWriting.close()
            server.waitUntilExit()
        }
        if let folder { try FileManager.default.removeItem(at: folder) }
    }

    private func client() throws -> AccountServerClient {
        let path: String = socket
        return AccountServerClient(clientID: UUID()) { try await UnixByteStream(path: path) }
    }

    private func browser(
        _ sessions: RemoteBrowserSessions, server serverID: String, client: AccountServerClient,
        profile: BrowserDataProfile
    ) -> BrowserSessionController {
        sessions.makeSession(serverID: serverID, profile: profile,
                             factory: WebKitBrowserSessionFactory()) { client }
    }

    private func wait(_ what: String, _ controller: BrowserSessionController,
                      for seconds: Double = 30, until done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            if Date() > deadline {
                XCTFail("\(what): title \(controller.state.title ?? "-"), error \(controller.state.errorDescription ?? "-")")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func testLocalhostLoadsThroughTheServerWithMoreConnectionsThanItsLanes() async throws {
        let sessions = RemoteBrowserSessions()
        let profile = BrowserDataProfile(scope: .workspace, persistentStoreID: UUID())
        let client = try client()
        let controller = browser(sessions, server: "a", client: client, profile: profile)
        let address = try XCTUnwrap(URL(string: "http://localhost:\(web.port)/"))
        try controller.load(url: address)
        try await wait("page and its twenty requests", controller) { controller.state.title == "done 20" }
        XCTAssertEqual(controller.state.url, address)
        XCTAssertEqual(controller.currentAddress, address)
        let hosts = web.requests.compactMap { $0.header("host") }
        XCTAssertFalse(hosts.isEmpty)
        // The dev server sees its own address, whatever name the tab reached it by.
        XCTAssertTrue(hosts.allSatisfy { $0 == "localhost:\(web.port)" }, "\(hosts)")
        XCTAssertEqual(web.requests.filter { $0.path.hasPrefix("/slow") }.count, 20)

        // Another server's tab of the same profile does not get the first one's cookie.
        web.forget()
        let other = browser(sessions, server: "b", client: client, profile: profile)
        try other.load(url: try XCTUnwrap(URL(string: "http://localhost:\(web.port)/cookie")))
        try await wait("the other server", other) { other.state.title == "cookie" }
        XCTAssertEqual(web.requests.first?.header("cookie"), nil)
        // The same server's tab does.
        web.forget()
        let again = browser(sessions, server: "a", client: client, profile: profile)
        try again.load(url: try XCTUnwrap(URL(string: "http://localhost:\(web.port)/cookie")))
        try await wait("the same server", again) { again.state.title == "cookie" }
        XCTAssertEqual(web.requests.first?.header("cookie"), "seen=yes")
        XCTAssertEqual(sessions.routeCount, 2)
    }

    func testAServersPageShowsAFrameOfTheServer() async throws {
        let controller = browser(RemoteBrowserSessions(), server: "a", client: try client(),
                                 profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()))
        try controller.load(url: try XCTUnwrap(URL(string: "http://localhost:\(web.port)/frame?\(web.port)")))
        try await wait("the frame inside", controller) { controller.state.title == "holds cookie" }
        XCTAssertNil(controller.state.errorDescription)
    }

    func testLargeAnswersSideBySideArriveWhole() async throws {
        let sessions = RemoteBrowserSessions()
        let controller = browser(sessions, server: "a", client: try client(),
                                 profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()))
        try controller.load(url: try XCTUnwrap(URL(string: "http://localhost:\(web.port)/bigs")))
        try await wait("page", controller) { controller.state.title?.hasPrefix("done") == true }
        XCTAssertEqual(controller.state.title, "done \(10 * 1_048_576)")
    }

    func testAWebSocketOfALocalPageGoesThroughTheServer() async throws {
        let controller = browser(RemoteBrowserSessions(), server: "a", client: try client(),
                                 profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()))
        try controller.load(url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(web.port)/socket")))
        try await wait("the echo", controller) { controller.state.title == "echo ping" }
    }

    func testWhatIsClickedInAPaneOfAnotherServerOpensFromIt() async throws {
        var opened: [String] = []
        var origins: [[String: String]] = []
        let model = try AppModel(
            channel: .development, applicationSupportDirectory: folder.appendingPathComponent("app"),
            terminalEngine: nil, startsTerminalProcesses: true,
            browserLauncherURL: folder.appendingPathComponent("myterm-browser"),
            textFileOpenCommandRunner: { command, environment, _, completion in
                opened.append(command.path)
                origins.append(environment)
                completion(0)
            },
            externalFileOpener: { _ in false }, externalWebOpener: { _, _, _ in false },
            isApplicationActive: { false })
        defer { UserDefaults.standard.removePersistentDomain(forName: "MyTermTests.app") }
        model.updateGlobalSettings {
            $0.textFileOpenCommand = "editor {file}"
            $0.webLinkDestination = .myterm
            $0.usesConversations = true
        }
        let client = try client()
        model.remotePanes.connect(localServerID: "mac", makeServer: { _ in
            .init(channel: { client.terminal(session: $0) }, clientID: client.clientID,
                  launch: { try await client.launch($0) }, stop: { try await client.stop(session: $0) }, client: client)
        }, closing: {})
        model.remotePanes.update(servers: [
            .init(id: "mac", name: "Mac", platform: "macos", signingKey: ""),
            .init(id: "linux", name: "Linux box", platform: "linux", signingKey: ""),
        ])
        let workspaceID = model.store.selectedWorkspaceID
        model.createTerminalTab(on: .server("linux"))
        for _ in 0..<200 where model.store.selectedWorkspace.selectedTab?.serverID == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let source = try XCTUnwrap(model.store.selectedWorkspace.selectedTab?.id)
        func tabs() -> [MyTermCore.Tab] { model.store.selectedWorkspace.allTabs }

        let page = folder.appendingPathComponent("page.html")
        try Data("<title>report</title>".utf8).write(to: page)
        await model.openRemoteFile("page.html", relativeTo: folder.path, serverID: "linux",
                                   workspaceID: workspaceID, tabID: source).value
        let shown = try XCTUnwrap(tabs().first { $0.browserSession?.url.path == page.path })
        XCTAssertEqual(shown.serverID, "linux")
        let controller = try XCTUnwrap(shown.browserSession.flatMap { model.browserController(for: $0.id) })
        try await wait("the page", controller) { controller.state.title == "report" }

        try Data("notes".utf8).write(to: folder.appendingPathComponent("notes.txt"))
        await model.openRemoteFile(folder.appendingPathComponent("notes.txt").path, relativeTo: nil,
                                   serverID: "linux", workspaceID: workspaceID, tabID: source).value
        let copy = try XCTUnwrap(opened.first)
        XCTAssertTrue(copy.hasPrefix(RemoteFiles.cacheRoot.path), copy)
        XCTAssertEqual(try String(contentsOfFile: copy, encoding: .utf8), "notes")

        // An editor that saves by writing a new file over the copy must fail, not lose the edit.
        XCTAssertThrowsError(try Data("edited".utf8).write(to: URL(fileURLWithPath: copy), options: .atomic))
        XCTAssertThrowsError(try Data("edited".utf8).write(to: URL(fileURLWithPath: copy)))

        // What the opener then shows is a tab of this Mac that says whose file it is.
        let environment = try XCTUnwrap(origins.first)
        let workspaceVariable = try XCTUnwrap(environment[MyTermBrowserLauncher.workspaceIDEnvironmentKey])
        let tabVariable = try XCTUnwrap(environment[MyTermBrowserLauncher.tabIDEnvironmentKey])
        let paneVariable = try XCTUnwrap(environment[MyTermBrowserLauncher.paneIDEnvironmentKey])
        let viewer = "http://localhost:17877/?file=notes.txt"
        let payload = Data(viewer.utf8).base64EncodedString()
        model.open([try XCTUnwrap(URL(string:
            "myterm://browser/\(workspaceVariable)/\(tabVariable)/\(paneVariable)?url=\(payload)"))])
        let editor = try XCTUnwrap(tabs().first { $0.browserSession?.url.absoluteString == viewer })
        XCTAssertNil(editor.serverID)
        XCTAssertEqual(model.tabServerLabel(of: editor), "Linux box · read-only")
        XCTAssertEqual(model.tabShortLabel(of: editor), "read-only")
        XCTAssertEqual(model.copyNotice(for: editor), "Read-only copy of a file on Linux box. Changes aren’t saved back.")

        let count = tabs().count
        try model.store.selectTab(
            workspaceID: workspaceID,
            tabGroupID: try XCTUnwrap(model.store.selectedWorkspace.groupID(containing: source)), tabID: source)
        await model.openRemoteFile(folder.path, relativeTo: nil, serverID: "linux",
                                   workspaceID: workspaceID, tabID: source).value
        for _ in 0..<200 where tabs().count == count { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(tabs().contains { $0.serverID == "linux" && $0.terminalSession?.workingDirectory?.path == folder.path })

        let address = try XCTUnwrap(URL(string: "http://localhost:\(web.port)/cookie"))
        model.openRemoteURL(address, serverID: "linux", workspaceID: workspaceID, tabID: source)
        for _ in 0..<500 where !tabs().contains(where: { $0.browserSession?.url == address }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let link = try XCTUnwrap(tabs().first { $0.browserSession?.url == address })
        XCTAssertEqual(link.serverID, "linux")
        let linked = try XCTUnwrap(link.browserSession.flatMap { model.browserController(for: $0.id) })
        try await wait("the link", linked) { linked.state.title == "cookie" }
        XCTAssertNil(model.errorDescription)

        // From the click itself: what the terminal view calls for a link under the pointer.
        let sessionID = try XCTUnwrap(tabs().first { $0.id == source }?.terminalSession?.id)
        let terminal = try XCTUnwrap(model.terminalSession(for: sessionID) as? RemoteTerminalSession).terminal
        try Data("clicked".utf8).write(to: folder.appendingPathComponent("clicked.txt"))
        XCTAssertEqual(terminal.onRemoteLink?(folder.appendingPathComponent("clicked.txt").path), true)
        for _ in 0..<500 where opened.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(opened.count, 2)
        XCTAssertEqual(try opened.last.map { try String(contentsOfFile: $0, encoding: .utf8) }, "clicked")

        let printed = try XCTUnwrap(URL(string: "http://localhost:\(web.port)/cookie?from=terminal"))
        XCTAssertEqual(terminal.onRemoteLink?(printed.absoluteString), true)
        for _ in 0..<200 where !tabs().contains(where: { $0.browserSession?.url == printed }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(tabs().first { $0.browserSession?.url == printed }?.serverID, "linux")

        // And what a conversation's text calls when a link in it is clicked.
        model.createConversationTab(on: .server("linux"))
        var conversation: ConversationPaneSession?
        for _ in 0..<500 {
            conversation = tabs().compactMap(\.conversationSession).first
            if conversation != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let pane = try XCTUnwrap(conversation, model.errorDescription ?? "no conversation pane")
        let talk = model.conversationViewModel(for: pane, workspaceID: workspaceID)
        let said = try XCTUnwrap(URL(string: "http://localhost:\(web.port)/cookie?from=conversation"))
        talk.open(said, fromAgent: false)
        for _ in 0..<200 where !tabs().contains(where: { $0.browserSession?.url == said }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(tabs().first { $0.browserSession?.url == said }?.serverID, "linux")
        try Data("said".utf8).write(to: folder.appendingPathComponent("said.txt"))
        talk.open(folder.appendingPathComponent("said.txt"), fromAgent: false)
        for _ in 0..<500 where opened.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try opened.dropFirst(2).first.map { try String(contentsOfFile: $0, encoding: .utf8) }, "said")

        await model.openRemoteFile("missing.txt", relativeTo: folder.path, serverID: "linux",
                                   workspaceID: workspaceID, tabID: source).value
        XCTAssertNotNil(model.errorDescription)
    }

    func testAPageOnOnePortCallsAnAPIOnAnother() async throws {
        let api = try await LocalHTTPServer()
        defer { api.stop() }
        let controller = browser(RemoteBrowserSessions(), server: "a", client: try client(),
                                 profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()))
        try controller.load(url: try XCTUnwrap(URL(string: "http://localhost:\(web.port)/calls?\(api.port)")))
        try await wait("the calls", controller) {
            controller.state.title.map { !$0.isEmpty && $0 != "loading" } == true
        }
        XCTAssertEqual(controller.state.title, "fetch=api xhr=api socket=echo ping")
        let origins = api.requests.compactMap { $0.header("origin") }
        XCTAssertFalse(origins.isEmpty)
        XCTAssertTrue(origins.allSatisfy { $0 == "http://localhost:\(web.port)" }, "\(origins)")
        XCTAssertTrue(api.requests.allSatisfy { $0.header("host") == "localhost:\(api.port)" })
    }

    func testTwentyQuietWebSocketsStayOpenBesideTwentyDownloads() async throws {
        let controller = browser(RemoteBrowserSessions(), server: "a", client: try client(),
                                 profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()))
        try controller.load(url: try XCTUnwrap(URL(string: "http://localhost:\(web.port)/quiet")))
        try await wait("twenty sockets", controller) { controller.state.title == "quiet" }
        try await Task.sleep(for: .seconds(60))
        _ = try await controller.webView.evaluateJavaScript("window.go(); 1")
        try await wait("the downloads and echoes", controller) {
            controller.state.title?.hasPrefix("done") == true
        }
        XCTAssertEqual(controller.state.title, "done 20 echoes, \(20 * 1_048_576) bytes, 0 closed")
    }

    /// The certificate is for `localhost`, which the tab reaches under another name. It is refused
    /// for the same reason a tab on the server itself would refuse it: nobody vouches for it.
    func testASelfSignedCertificateIsRefusedAsALocalTabRefusesIt() async throws {
        let key = folder.appendingPathComponent("key.pem").path
        let certificate = folder.appendingPathComponent("cert.pem").path
        let port = try await freePort()
        try run("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                                     "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost",
                                     "-keyout", key, "-out", certificate]).waitUntilExit()
        let site = try run("/usr/bin/openssl", ["s_server", "-accept", "\(port)", "-www",
                                                "-cert", certificate, "-key", key])
        defer { site.terminate() }
        try await Task.sleep(for: .seconds(1))
        let address = try XCTUnwrap(URL(string: "https://localhost:\(port)/"))

        let local = WebKitBrowserSessionFactory().makeSession(
            profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()))
        try local.load(url: address)
        try await wait("the local tab's refusal", local) { local.state.errorDescription != nil }
        let remote = browser(RemoteBrowserSessions(), server: "a", client: try client(),
                             profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()))
        try remote.load(url: address)
        try await wait("the remote tab's refusal", remote) { remote.state.errorDescription != nil }
        XCTAssertEqual(remote.state.errorDescription, local.state.errorDescription)
    }

    /// A real dev server, when `TEST_NODE` and `TEST_VITE` (vite's `bin/vite.js`) name one.
    func testAViteDevServerReloadsAPageInPlace() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let node = environment["TEST_NODE"], let vite = environment["TEST_VITE"] else {
            throw XCTSkip("TEST_NODE and TEST_VITE are not set")
        }
        let project = folder.appendingPathComponent("site", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
        try Data(#"<!doctype html><title>loading</title><script type="module" src="/main.js"></script>"#.utf8)
            .write(to: project.appendingPathComponent("index.html"))
        func write(_ version: String) throws {
            try Data("export const version = '\(version)'\n".utf8)
                .write(to: project.appendingPathComponent("version.js"))
        }
        try write("one")
        try Data("""
        import { version } from './version.js'
        window.started = (window.started || 0) + 1
        document.title = version
        import.meta.hot.accept('./version.js', next => document.title = next.version)
        """.utf8).write(to: project.appendingPathComponent("main.js"))
        let port = try await freePort()
        let server = try run(node, [vite, project.path, "--port", "\(port)", "--strictPort"])
        defer { server.terminate() }
        let address = try XCTUnwrap(URL(string: "http://localhost:\(port)/"))
        let deadline = Date().addingTimeInterval(30)
        while (try? await URLSession.shared.data(from: address)) == nil {
            guard Date() < deadline else { return XCTFail("vite did not start") }
            try await Task.sleep(for: .milliseconds(200))
        }
        let controller = browser(RemoteBrowserSessions(), server: "a", client: try client(),
                                 profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()))
        try controller.load(url: address)
        try await wait("the page", controller) { controller.state.title == "one" }
        _ = try await controller.webView.evaluateJavaScript("window.kept = true; 1")
        // The page's socket to the dev server has to be up before a change can reach it.
        try await Task.sleep(for: .seconds(2))
        try write("two")
        try await wait("the change", controller) { controller.state.title == "two" }
        let kept = try await controller.webView.evaluateJavaScript("[window.kept, window.started].join()")
        XCTAssertEqual(kept as? String, "true,1", "the page was loaded again rather than updated")
    }

    private func freePort() async throws -> UInt16 {
        let holder = try await LocalHTTPServer()
        holder.stop()
        return holder.port
    }

    @discardableResult
    private func run(_ program: String, _ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.standardInput = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }

    func testAFileAndWhatItPointsAtComeFromTheServer() async throws {
        let page = folder.appendingPathComponent("page.html")
        try Data("<title>from the server</title><link rel=stylesheet href=look.css><p>hello".utf8).write(to: page)
        try Data("p { color: rgb(1, 2, 3) }".utf8).write(to: folder.appendingPathComponent("look.css"))
        let sessions = RemoteBrowserSessions()
        let controller = browser(sessions, server: "a", client: try client(),
                                 profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()))
        try controller.load(url: page)
        try await wait("the file", controller) {
            controller.state.title == "from the server" && !controller.state.isLoading
        }
        XCTAssertEqual(controller.state.url?.scheme, "file")
        XCTAssertEqual(controller.state.url?.path, page.path)
        let colour = try await controller.webView.evaluateJavaScript(
            "getComputedStyle(document.querySelector('p')).color", in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(colour as? String, "rgb(1, 2, 3)")
    }

    func testAFileOpensInATabThatShowsAWebPageAndBackReturnsToIt() async throws {
        let site = try await LocalHTTPServer()
        defer { site.stop() }
        let page = folder.appendingPathComponent("page.html")
        try Data("<title>a file</title><p>hello".utf8).write(to: page)
        let controller = browser(RemoteBrowserSessions(), server: "a", client: try client(),
                                 profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()))
        let address = try XCTUnwrap(URL(string: "http://localhost:\(site.port)/cookie"))
        try controller.load(url: address)
        try await wait("the web page", controller) {
            controller.state.title == "cookie" && !controller.state.isLoading
        }

        try controller.load(url: page)
        try await wait("the file", controller) { controller.state.title == "a file" && !controller.state.isLoading }
        XCTAssertNil(controller.state.errorDescription)

        controller.goBack()
        try await wait("back", controller) {
            controller.state.title == "cookie" && !controller.state.isLoading
        }
        controller.goForward()
        try await wait("forward", controller) { controller.state.title == "a file" && !controller.state.isLoading }
        XCTAssertNil(controller.state.errorDescription)

        // A web page still cannot send the tab to a file by itself.
        controller.goBack()
        try await wait("back again", controller) {
            controller.state.title == "cookie" && !controller.state.isLoading
        }
        _ = try await controller.webView.evaluateJavaScript(
            "location.href = 'myterm-server-file://server\(page.path)'; 1")
        try await wait("refusal", controller) { controller.state.errorDescription != nil }
        XCTAssertEqual(controller.currentAddress?.scheme, "http")
    }

    func testAPageFromTheServerCannotReadOutsideItsFolder() async throws {
        let manager = FileManager.default
        let site = folder.appendingPathComponent("site", isDirectory: true)
        let outside = folder.appendingPathComponent("outside", isDirectory: true)
        try manager.createDirectory(at: site, withIntermediateDirectories: false)
        try manager.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data("window.leaked = (window.leaked || '') + document.currentScript.getAttribute('data-name') + ' '".utf8)
            .write(to: outside.appendingPathComponent("secret.js"))
        try manager.createSymbolicLink(at: site.appendingPathComponent("link.js"),
                                       withDestinationURL: outside.appendingPathComponent("secret.js"))
        try Data("window.beside = true".utf8).write(to: site.appendingPathComponent("beside.js"))
        try Data("p { color: rgb(1, 2, 3) }".utf8).write(to: site.appendingPathComponent("page.css"))
        let secret = outside.appendingPathComponent("secret.js").path
        let sources = ["absolute": "myterm-server-file://server\(secret)", "dots": "../outside/secret.js",
                       "encoded": "%2e%2e/outside/secret.js", "slash": "..%2foutside%2fsecret.js",
                       "link": "link.js"]
        let scripts = sources.map { "<script data-name=\"\($0.key)\" src=\"\($0.value)\"></script>" }.joined()
        let page = site.appendingPathComponent("page.html")
        try Data("""
        <title>loading</title><link rel="stylesheet" href="page.css"><p>words</p>\(scripts)
        <script src="beside.js"></script>
        <script>
        window.addEventListener('load', async () => {
          const fetched = []
          for (const address of ['myterm-server-file://server\(secret)', '../outside/secret.js', 'link.js']) {
            try { const reply = await fetch(address); fetched.push(reply.ok ? await reply.text() : 'refused') }
            catch { fetched.push('refused') }
          }
          window.fetched = fetched.join(' ')
          document.title = 'done'
        })
        </script>
        """.utf8).write(to: page)
        let client = try client()
        let controller = RemoteBrowserSessions().makeSession(
            serverID: "a", profile: BrowserDataProfile(scope: .workspace, persistentStoreID: UUID()),
            factory: WebKitBrowserSessionFactory()) { client }
        controller.allowsLocalFileJavaScript = true
        try controller.load(url: page)
        try await wait("page", controller) { controller.state.title == "done" }
        let seen = try await controller.webView.evaluateJavaScript(
            "[String(window.leaked), String(window.beside), window.fetched, getComputedStyle(document.querySelector('p')).color].join('|')")
        XCTAssertEqual(seen as? String, "undefined|true|refused refused refused|rgb(1, 2, 3)")

        // A script that sends the tab to a file elsewhere takes its folder with it nowhere.
        _ = try await controller.webView.evaluateJavaScript(
            "location.href = 'myterm-server-file://server\(secret)'; 1")
        try await wait("navigation", controller) { controller.state.errorDescription != nil }
        XCTAssertEqual(controller.currentAddress?.path, page.path)

        // The server refuses it too, whoever asks.
        do {
            _ = try await client.readFile(path: site.appendingPathComponent("link.js").path, offset: 0,
                                          length: 16, within: site.path)
            XCTFail("a link led out of the folder")
        } catch {
            XCTAssertEqual(error as? AccountError,
                           .refused("That file is outside the folder that was opened."))
        }
    }

    func testAFileIsReadWholeFromTheServerAndAFolderIsSaidToBeOne() async throws {
        let original = folder.appendingPathComponent("notes.txt")
        let bytes = Data((0..<100_000).map { UInt8($0 % 251) })
        try bytes.write(to: original)
        let client = try client()
        let read: RemoteFiles.Read = { client.fileContents(path: $0) }
        let copy = try await RemoteFiles.download(original.path, serverID: "a", read: read,
                                                  into: folder.appendingPathComponent("cache"))
        XCTAssertEqual(copy.lastPathComponent, "notes.txt")
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        let mode = try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o400)
        // The closed folder still takes the next download, and has to be opened to be cleared away.
        let copyFolder = copy.deletingLastPathComponent().path
        defer {
            XCTAssertNoThrow(try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: copyFolder))
        }
        try Data("newer".utf8).write(to: original)
        let again = try await RemoteFiles.download(original.path, serverID: "a", read: read,
                                                   into: folder.appendingPathComponent("cache"))
        XCTAssertEqual(try String(contentsOf: again, encoding: .utf8), "newer")
        do {
            for try await _ in read(folder.path) {}
            XCTFail("a folder was read")
        } catch {
            XCTAssertEqual(error as? AccountError, .refused(RemoteFiles.folderRefusal))
        }
    }
}

private final class UnixByteStream: AccountByteStream, @unchecked Sendable {
    let incoming: AsyncThrowingStream<Data, Error>
    private let connection: NWConnection

    init(path: String) async throws {
        let connection = NWConnection(to: .unix(path: path), using: .tcp)
        self.connection = connection
        let (incoming, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        self.incoming = incoming
        connection.start(queue: .global())
        @Sendable func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
                if let data, !data.isEmpty { continuation.yield(data) }
                if let error { continuation.finish(throwing: error) }
                else if complete { continuation.finish() }
                else { receive() }
            }
        }
        receive()
    }

    func send(_ bytes: Data) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    func close() async { connection.cancel() }
}

/// One request per connection, answered and closed.
private final class LocalHTTPServer: @unchecked Sendable {
    struct Request {
        let path: String
        let headers: [String: String]
        func header(_ name: String) -> String? { headers[name] }
    }

    private let listener: NWListener
    private let lock = NSLock()
    private var recorded: [Request] = []
    private(set) var port: UInt16 = 0

    var requests: [Request] { lock.withLock { recorded } }
    func forget() { lock.withLock { recorded = [] } }
    func stop() { listener.cancel() }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] in self?.serve($0, Data()) }
        listener.start(queue: .global())
        while listener.port == nil || listener.port?.rawValue == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        port = listener.port?.rawValue ?? 0
    }

    private func serve(_ connection: NWConnection, _ held: Data) {
        if held.isEmpty { connection.start(queue: .global()) }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, let data, error == nil else { return connection.cancel() }
            let all = held + data
            guard all.range(of: Data("\r\n\r\n".utf8)) != nil else {
                return complete ? connection.cancel() : serve(connection, all)
            }
            var lines = String(decoding: all, as: UTF8.self).components(separatedBy: "\r\n")
            let path = lines.removeFirst().split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let headers = Dictionary(lines.compactMap { line -> (String, String)? in
                guard let colon = line.firstIndex(of: ":") else { return nil }
                return (line[..<colon].lowercased(), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
            }, uniquingKeysWith: { first, _ in first })
            lock.withLock { recorded.append(Request(path: path, headers: headers)) }
            if let key = headers["sec-websocket-key"] {
                echo(connection, key: key)
            } else {
                answer(connection, path, headers)
            }
        }
    }

    /// Accepts the socket and sends the first short message back as "echo <message>".
    private func echo(_ connection: NWConnection, key: String) {
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
            .base64EncodedString()
        let reply = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in })
        // A client's frame: two bytes of header, four of mask, then the masked text.
        connection.receive(minimumIncompleteLength: 6, maximumLength: 131) { data, _, _, _ in
            guard let data, data.count >= 6 else { return connection.cancel() }
            let bytes = [UInt8](data)
            let text = bytes.dropFirst(6).prefix(Int(bytes[1] & 0x7F)).enumerated()
                .map { $0.element ^ bytes[2 + $0.offset % 4] }
            let answer = Data("echo ".utf8) + Data(text)
            connection.send(content: Data([0x81, UInt8(answer.count)]) + answer,
                            completion: .contentProcessed { _ in })
        }
    }

    private func answer(_ connection: NWConnection, _ path: String, _ headers: [String: String]) {
        let body: String
        var extra = ""
        var delay = 0.0
        var type = "text/html"
        switch path.prefix(while: { $0 != "?" }) {
        case "/calls":
            let port = path.split(separator: "?").last.map(String.init) ?? ""
            body = """
            <title>loading</title><script>
            const api = 'http://localhost:\(port)'
            const fetched = fetch(api + '/api', { credentials: 'include' }).then(r => r.text())
            const asked = new Promise((done, failed) => {
              const request = new XMLHttpRequest()
              request.open('GET', api + '/api')
              request.onload = () => done(request.responseText)
              request.onerror = () => failed('xhr')
              request.send()
            })
            const echoed = new Promise((done, failed) => {
              const socket = new WebSocket('ws://localhost:\(port)/ws')
              socket.onopen = () => socket.send('ping')
              socket.onmessage = event => done(event.data)
              socket.onerror = () => failed('socket')
            })
            Promise.all([fetched, asked, echoed]).then(
              ([a, b, c]) => document.title = `fetch=${a} xhr=${b} socket=${c}`,
              error => document.title = 'failed ' + error)
            </script>
            """
        case "/frame":
            // One by the address as written and one relative, which is the one a page may look into.
            let port = path.split(separator: "?").last.map(String.init) ?? ""
            body = """
            <title>loading</title><iframe src="http://localhost:\(port)/api"></iframe>
            <iframe src="/cookie" onload="document.title = 'holds ' + this.contentDocument.title"></iframe>
            """
        case "/api":
            // Only the page's real origin may read it, as a dev API is set up.
            body = "api"
            type = "text/plain"
            extra = "Access-Control-Allow-Origin: \(headers["origin"] ?? "null")\r\n"
                + "Access-Control-Allow-Credentials: true\r\n"
        case "/quiet":
            body = """
            <title>loading</title><script>
            let closed = 0
            const sockets = [...Array(20).keys()].map(() => new Promise(done => {
              const socket = new WebSocket('ws://' + location.host + '/ws')
              socket.onopen = () => done(socket)
              socket.onclose = () => closed++
            }))
            // The test keeps the quiet: a page that is in no window may have its timers held.
            const asked = new Promise(done => window.go = done)
            Promise.all(sockets).then(async open => {
              document.title = 'quiet'
              await asked
              const sizes = await Promise.all([...Array(20).keys()].map(
                i => fetch('/big?' + i).then(r => r.text()).then(t => t.length)))
              const echoes = await Promise.all(open.map(socket => new Promise(done => {
                socket.onmessage = event => done(event.data)
                socket.send('ping')
              })))
              document.title = `done ${echoes.filter(e => e === 'echo ping').length} echoes, `
                + `${sizes.reduce((a, b) => a + b, 0)} bytes, ${closed} closed`
            }).catch(error => document.title = 'done failed ' + error)
            </script>
            """
        case "/":
            // Twenty at once, each held a moment, so they cannot take turns on a few connections.
            body = """
            <title>loading</title><script>
            Promise.all([...Array(20).keys()].map(i => fetch('/slow?' + i).then(r => r.text())))
              .then(all => document.title = 'done ' + all.length, e => document.title = 'failed ' + e)
            </script>
            """
            extra = "Set-Cookie: seen=yes; Max-Age=600\r\n"
        case "/socket":
            body = """
            <title>loading</title><script>
            const socket = new WebSocket('ws://' + location.host + '/ws')
            socket.onopen = () => socket.send('ping')
            socket.onmessage = event => document.title = event.data
            socket.onerror = () => document.title = 'failed'
            </script>
            """
        case "/big":
            body = String(repeating: "x", count: 1_048_576)
        case "/bigs":
            body = """
            <title>loading</title><script>
            Promise.all([...Array(10).keys()].map(i => fetch('/big?' + i).then(r => r.text())))
              .then(all => document.title = 'done ' + all.reduce((n, t) => n + t.length, 0),
                    e => document.title = 'done failed ' + e)
            </script>
            """
        case "/cookie":
            body = "<title>cookie</title>"
        default:
            body = "ok"
            delay = 0.3
        }
        let reply = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\n\(extra)Content-Length: \(body.utf8.count)\r\n"
            + "Connection: close\r\n\r\n\(body)"
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
