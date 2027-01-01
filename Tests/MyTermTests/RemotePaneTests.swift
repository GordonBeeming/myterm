import AppKit
import Foundation
import MyTermCore
import MyTermPlatform
import MyTermRemote
import XCTest
@testable import MyTerm
@testable import MyTermUI

private final class FakeChannel: RemoteTerminalChannel, @unchecked Sendable {
    let events: AsyncStream<AccountTerminal.Event>
    private let continuation: AsyncStream<AccountTerminal.Event>.Continuation
    private let lock = NSLock()
    private var recorded: [String] = []

    var calls: [String] { lock.withLock { recorded } }

    init() { (events, continuation) = AsyncStream.makeStream() }

    private func record(_ call: String) { lock.withLock { recorded.append(call) } }
    func send(_ event: AccountTerminal.Event) { continuation.yield(event) }
    func acknowledgeCheckpoint(_ sequence: UInt64) async throws { record("ack \(sequence)") }
    func setControl(_ take: Bool) async throws { record("control \(take)") }
    func sendInput(_ input: Data) async throws { record("input \(String(decoding: input, as: UTF8.self))") }
    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) async throws {
        record("resize \(columns)x\(rows)")
    }
    func close() async { record("close") }
}

@MainActor
final class RemotePaneTests: XCTestCase {
    private let mine = UUID()

    private func controller(_ owner: UUID?, connected: Bool = true) -> NativeTerminalWire.Controller {
        .init(owner: owner, revision: 1, ownerConnected: connected)
    }

    private func pane() -> RemoteTerminalSession {
        RemoteTerminalSession(serverName: "Linux box", runtimeConfiguration: .init())
    }

    func testARemovedServerKeepsItsNameAcrossLaunchesAndOnAMacThatNeverSawIt() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let seen = RemotePanes()
        seen.namesFile = file
        seen.update(servers: [.init(id: "linux", name: "Build box", platform: "linux", signingKey: "key")])
        seen.update(servers: [])
        XCTAssertEqual(seen.name(of: "linux"), "Build box")

        let relaunched = RemotePanes()
        relaunched.namesFile = file
        XCTAssertEqual(relaunched.name(of: "linux"), "Build box")

        var layout = AccountLayout()
        layout.unknownFields.values["removedServers"] = .array([
            .object(["id": .string("old"), "name": .string("Old laptop")])
        ])
        let fresh = RemotePanes()
        fresh.update(servers: layout.servers, removedNames: RemotePanes.removedNames(in: layout))
        XCTAssertEqual(fresh.name(of: "old"), "Old laptop")
    }

    func testReopeningAClosedTabOfAnotherServerStartsAShellThereAgain() async throws {
        try await reopenAfterClosing { model, tab in model.closeTab(tab) }
    }

    /// Command-W takes the same way out as the tab's close button.
    func testReopeningAPaneOfAnotherServerClosedFromTheKeyboardStartsAShellThereAgain() async throws {
        try await reopenAfterClosing { model, _ in model.closeFocusedPaneOrTab() }
    }

    func testMovingAReopenedPaneBeforeItsShellStartsKeepsTheShell() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = UserDefaults.standard
        let previous = settings.object(forKey: AppModel.reopenClosedItemsSettingKey)
        settings.set(true, forKey: AppModel.reopenClosedItemsSettingKey)
        defer { settings.set(previous, forKey: AppModel.reopenClosedItemsSettingKey) }
        let model = try AppModel(channel: .development, applicationSupportDirectory: directory,
                                 terminalEngine: nil, isApplicationActive: { false })
        var started: [UUID] = [], held: CheckedContinuation<Void, Never>?
        let stopped = Stopped()
        model.remotePanes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { _ in FakeChannel() }, clientID: mine,
                  launch: { _ in
                      let id = UUID(); started.append(id)
                      // The second shell, the reopened one, is slow to start.
                      if started.count == 2 { await withCheckedContinuation { held = $0 } }
                      return id
                  },
                  stop: { stopped.add($0) })
        }, closing: {})
        model.remotePanes.update(servers: servers())
        let workspaceID = model.store.selectedWorkspaceID
        let groupID = model.store.selectedWorkspace.focusedTabGroupID
        model.open(.terminal, onOtherServer: "linux", at: .tab(workspaceID, groupID), directory: "/srv/app")
        try await wait { model.store.selectedWorkspace.selectedTab?.serverID == "linux" }
        let tab = try XCTUnwrap(model.store.selectedWorkspace.selectedTab)
        model.closeTab(tab.id)
        try await wait("stopped") { stopped.all == [started[0]] }
        model.reopenClosedItem()
        try await wait("the new shell asked for") { held != nil }

        _ = try model.store.moveTabToNewGroup(
            workspaceID: workspaceID, sourceTabGroupID: groupID, tabID: tab.id,
            beside: groupID, edge: .right)
        held?.resume()

        try await wait("the moved tab to hold the new shell") {
            model.store.selectedWorkspace.tab(id: tab.id)?.serverSessionID == started[1].uuidString
        }
        XCTAssertEqual(stopped.all, [started[0]])
    }

    func testABrowserTabThatBeginsAWorkspaceUsesThatWorkspacesProfile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try AppModel(channel: .development, applicationSupportDirectory: directory,
                                 terminalEngine: nil, isApplicationActive: { false })
        model.updateGlobalSettings { $0.browserDataScope = .workspace }
        model.remotePanes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { _ in FakeChannel() }, clientID: mine, launch: { _ in UUID() }, stop: { _ in })
        }, closing: {})
        model.remotePanes.update(servers: servers())
        let first = model.store.selectedWorkspaceID
        await model.open(.browser, onOtherServer: "linux",
                         at: .tab(first, model.store.selectedWorkspace.focusedTabGroupID)).value
        let firstsProfile = try XCTUnwrap(model.store.selectedWorkspace.selectedTab?.browserSession?.profile)

        await model.open(.browser, onOtherServer: "linux", at: .workspace(nil)).value

        XCTAssertNotEqual(model.store.selectedWorkspaceID, first)
        let profile = try XCTUnwrap(model.store.selectedWorkspace.selectedTab?.browserSession?.profile)
        XCTAssertNotEqual(profile.persistentStoreID, firstsProfile.persistentStoreID)
    }

    /// Another browser cannot reach a name only the server's network answers.
    func testAPrivateDNSLinkOfAServerOpensBesideItsPaneRatherThanInAnotherBrowser() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var external: [URL] = []
        let model = try AppModel(channel: .development, applicationSupportDirectory: directory,
                                 terminalEngine: nil,
                                 externalWebOpener: { url, _, _ in external.append(url); return true },
                                 isApplicationActive: { false })
        model.updateGlobalSettings { $0.webLinkDestination = .application(bundleIdentifier: "com.apple.Safari") }
        model.remoteBrowsers.resolve = { host in
            host == "nas.corp.example" ? [Data([10, 1, 2, 3])] : [Data([93, 184, 216, 34])]
        }
        model.remotePanes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { _ in FakeChannel() }, clientID: mine, launch: { _ in UUID() }, stop: { _ in })
        }, closing: {})
        model.remotePanes.update(servers: servers())
        let workspaceID = model.store.selectedWorkspaceID
        await model.open(.terminal, onOtherServer: "linux",
                         at: .tab(workspaceID, model.store.selectedWorkspace.focusedTabGroupID)).value
        let source = try XCTUnwrap(model.store.selectedWorkspace.selectedTab)
        let wiki = try XCTUnwrap(URL(string: "https://nas.corp.example/wiki"))
        let public_ = try XCTUnwrap(URL(string: "https://example.com/"))

        model.openRemoteURL(wiki, serverID: "linux", workspaceID: workspaceID, tabID: source.id)
        try await wait("a pane for the private name") {
            model.store.selectedWorkspace.allTabs.contains { $0.browserSession?.url == wiki }
        }
        model.openRemoteURL(public_, serverID: "linux", workspaceID: workspaceID, tabID: source.id)
        try await wait("the other browser for a public one") { external == [public_] }
    }

    private func reopenAfterClosing(_ close: (AppModel, TabID) -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = UserDefaults.standard
        let previous = settings.object(forKey: AppModel.reopenClosedItemsSettingKey)
        settings.set(true, forKey: AppModel.reopenClosedItemsSettingKey)
        defer { settings.set(previous, forKey: AppModel.reopenClosedItemsSettingKey) }
        let model = try AppModel(channel: .development, applicationSupportDirectory: directory,
                                 terminalEngine: nil, isApplicationActive: { false })
        var launched: [AccountLaunchRequest] = [], started: [UUID] = [], attached: [UUID] = []
        let stopped = Stopped()
        var channels: [FakeChannel] = []
        model.remotePanes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { attached.append($0); let channel = FakeChannel(); channels.append(channel); return channel }, clientID: mine,
                  launch: { launched.append($0); let id = UUID(); started.append(id); return id },
                  stop: { stopped.add($0) })
        }, closing: {})
        model.remotePanes.update(servers: servers())
        let workspaceID = model.store.selectedWorkspaceID
        model.open(.terminal, onOtherServer: "linux",
                   at: .tab(workspaceID, model.store.selectedWorkspace.focusedTabGroupID), directory: "/srv/app")
        try await wait { model.store.selectedWorkspace.selectedTab?.serverID == "linux" }
        let tab = try XCTUnwrap(model.store.selectedWorkspace.selectedTab)
        try await wait { attached == [started[0]] }

        channels[0].send(.output(Data("make: done\r\n".utf8)))
        try await wait("its output") {
            model.remotePanes.panes[tab.id]?.contentSnapshot(maximumCharacters: 100).contains("make: done") == true
        }

        close(model, tab.id)
        try await wait("stopped") { stopped.all == [started[0]] }
        model.reopenClosedItem()

        try await wait("a new shell") { started.count == 2 && attached.last == started[1] }
        XCTAssertEqual(launched.last?.directory, "/srv/app")
        XCTAssertEqual(launched.last?.history?.contains("make: done"), true)
        XCTAssertEqual(model.store.selectedWorkspace.tab(id: tab.id)?.serverSessionID, started[1].uuidString)
        XCTAssertTrue(model.remotePanes.panes[tab.id]?.isRunning == true)
        model.closeTab(tab.id)
    }

    func testAnAttachmentOlderThanAMonthOutlivesTheNextLaunch() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func launch() throws -> AppModel {
            try AppModel(channel: .development, applicationSupportDirectory: directory,
                         terminalEngine: nil, isApplicationActive: { false })
        }
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhWpRkwAAAABJRU5ErkJggg=="))
        let attached = try await launch().conversationImageFiles.save(.data(png))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -90 * 24 * 60 * 60)], ofItemAtPath: attached.path)

        _ = try launch()
        // Tidying at launch happens off the main thread.
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertTrue(FileManager.default.fileExists(atPath: attached.path))
    }

    func testBrowserContextForAServersTerminalSendsThePictureThereAndTypesItsPath() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try AppModel(channel: .development, applicationSupportDirectory: directory,
                                 terminalEngine: nil, isApplicationActive: { false })
        let channel = FakeChannel()
        let session = UUID()
        model.remotePanes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { _ in channel }, clientID: mine, launch: { _ in session }, stop: { _ in })
        }, closing: {})
        model.remotePanes.update(servers: servers())
        let workspaceID = model.store.selectedWorkspaceID
        model.open(.terminal, onOtherServer: "linux",
                   at: .tab(workspaceID, model.store.selectedWorkspace.focusedTabGroupID), directory: nil)
        try await wait { model.store.selectedWorkspace.selectedTab?.serverID == "linux" }
        let tab = try XCTUnwrap(model.store.selectedWorkspace.selectedTab)
        let target = try XCTUnwrap(model.browserContextTargets(in: workspaceID).first { $0.tabID == tab.id })
        // Not controlled yet: said at once, as for any terminal that cannot take text.
        do {
            try await model.insertBrowserContext("look", screenshot: nil, target: target)
            XCTFail("typed without control")
        } catch {}

        channel.send(.control(.init(owner: mine, revision: 1, ownerConnected: true), rejected: false))
        try await wait("control") {
            (model.terminalSession(for: target.sessionID) as? RemoteTerminalSession)?.canInsertText == true
        }
        try await model.insertBrowserContext("look", screenshot: nil, target: target)
        try await wait("text") { channel.calls.contains("input look") }
        // This stand-in server takes no uploads. The caller hears of it, so the draft is kept, and
        // nothing is typed about a file that is not there.
        do {
            try await model.insertBrowserContext("picture", screenshot: Data([1, 2, 3]), target: target)
            XCTFail("the upload did not fail")
        } catch {}
        XCTAssertFalse(channel.calls.contains { $0.contains("picture") })
        model.closeTab(tab.id)
    }

    private func servers() -> [AccountLayout.Server] {
        [.init(id: "mac", name: "Mac", platform: "macos", signingKey: ""),
         .init(id: "linux", name: "Linux box", platform: "linux", signingKey: "")]
    }

    func testAPaneAttachesOnceItsServerIsKnownAndStopsThereWhenClosed() async throws {
        let panes = RemotePanes()
        let session = UUID()
        var stopped: [UUID] = []
        let channel = FakeChannel()
        let tabID = TabID()
        panes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { _ in channel }, clientID: mine, launch: { _ in session }, stop: { stopped.append($0) })
        }, closing: {})

        let pane = pane()
        panes.add(pane, tabID: tabID, serverID: "linux", session: session)
        XCTAssertFalse(pane.isLinked)
        panes.update(servers: servers())

        XCTAssertTrue(pane.isLinked)
        XCTAssertEqual(panes.otherServers.map(\.id), ["linux"])
        try await panes.stop(session: session, on: "linux")
        XCTAssertEqual(stopped, [session])
        panes.release(tabID)
        XCTAssertNil(panes.panes[tabID])
        for _ in 0..<100 where channel.calls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(channel.calls, ["close"])
    }

    private func listed(_ session: UUID, _ extra: String = "") throws -> AccountSession {
        try JSONDecoder().decode(AccountSession.self, from: Data(
            #"{"id":"\#(session.uuidString)","running":true\#(extra)}"#.utf8))
    }

    private func wait(_ what: String = "", until condition: () -> Bool,
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what, file: file, line: line)
    }

    private func window() -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    func testFortyPanesShareAFewConnectionsAndEachOneGetsOneWhenLookedAt() async throws {
        let panes = RemotePanes()
        panes.listingInterval = .milliseconds(20)
        let ids = (0..<40).map { _ in (TabID(), UUID()) }
        let listing = try ids.map { try listed($0.1, #","agent":"claude","agentState":"working","title":"t""#) }
        var opened: [UUID: [FakeChannel]] = [:]
        var stopped: [UUID] = []
        panes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { session in
                let channel = FakeChannel()
                opened[session, default: []].append(channel)
                return channel
            }, clientID: mine, launch: { _ in UUID() }, stop: { stopped.append($0) }, sessions: { listing })
        }, closing: {})
        panes.update(servers: servers())
        var agents = Set<TabID>(), titles = Set<TabID>()
        for (tabID, session) in ids {
            let pane = pane()
            pane.onEvent = { event in
                if case .serverAgentStatus = event { agents.insert(tabID) }
                if case .titleChanged = event { titles.insert(tabID) }
            }
            panes.add(pane, tabID: tabID, serverID: "linux", session: session)
        }
        let linked = { Set(ids.map(\.0).filter { panes.panes[$0]?.isLinked == true }) }
        XCTAssertEqual(linked().count, RemotePanes.attachedPerServer)
        try await wait("every pane hears from the list") { agents.count == 40 && titles.count == 40 }

        // Every tab in turn: the one looked at is attached, and the limit holds.
        let window = window()
        var looked: [TabID] = []
        for (tabID, _) in ids {
            let view = try XCTUnwrap(panes.panes[tabID]).terminalView()
            window.contentView?.addSubview(view)
            XCTAssertTrue(panes.panes[tabID]?.isLinked == true)
            XCTAssertLessThanOrEqual(linked().count, RemotePanes.attachedPerServer)
            view.removeFromSuperview()
            looked.append(tabID)
        }
        // What is left are the ones looked at most recently.
        XCTAssertEqual(linked(), Set(looked.suffix(RemotePanes.attachedPerServer)))
        // Going back to the first attaches it again, at the cost of the one unseen longest.
        let first = ids[0]
        window.contentView?.addSubview(try XCTUnwrap(panes.panes[first.0]).terminalView())
        XCTAssertTrue(panes.panes[first.0]?.isLinked == true)
        XCTAssertFalse(panes.panes[looked[looked.count - RemotePanes.attachedPerServer]]?.isLinked ?? true)
        XCTAssertGreaterThan(opened[first.1]?.count ?? 0, 1)
        // Giving a connection up closes it and stops nothing.
        try await wait("closed") { opened[ids[10].1]?.last?.calls.contains("close") == true }
        XCTAssertEqual(stopped, [])
        for (tabID, _) in ids { panes.release(tabID) }
    }

    func testPanesOnScreenAreNeverTakenFrom() async throws {
        let panes = RemotePanes()
        panes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { _ in FakeChannel() }, clientID: mine, launch: { _ in UUID() }, stop: { _ in })
        }, closing: {})
        panes.update(servers: servers())
        let window = window()
        let ids = (0..<(RemotePanes.attachedPerServer + 2)).map { _ in TabID() }
        for tabID in ids {
            let pane = pane()
            panes.add(pane, tabID: tabID, serverID: "linux", session: UUID())
            window.contentView?.addSubview(pane.terminalView())
        }
        XCTAssertEqual(panes.panes.values.filter(\.isLinked).count, ids.count)
        for tabID in ids { panes.release(tabID) }
    }

    func testEightSplitsAcrossTwoWindowsAllKeepTheirConnectionWhateverElseIsOpened() async throws {
        let panes = RemotePanes()
        panes.listingInterval = .milliseconds(20)
        var closed: [UUID: FakeChannel] = [:]
        panes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { session in
                let channel = FakeChannel()
                closed[session] = channel
                return channel
            }, clientID: mine, launch: { _ in UUID() }, stop: { _ in })
        }, closing: {})
        panes.update(servers: servers())
        let windows = [window(), window()]
        var visible: [(TabID, UUID)] = []
        for index in 0..<8 {
            let ids = (TabID(), UUID())
            let pane = pane()
            panes.add(pane, tabID: ids.0, serverID: "linux", session: ids.1)
            windows[index % 2].contentView?.addSubview(pane.terminalView())
            visible.append(ids)
        }
        XCTAssertTrue(visible.allSatisfy { panes.panes[$0.0]?.isLinked == true })

        // Twenty more tabs, each added, looked at in a third window and left.
        let other = window()
        var others: [TabID] = []
        for _ in 0..<20 {
            let tabID = TabID()
            let pane = pane()
            panes.add(pane, tabID: tabID, serverID: "linux", session: UUID())
            other.contentView?.addSubview(pane.terminalView())
            XCTAssertTrue(pane.isLinked)
            pane.terminalView().removeFromSuperview()
            others.append(tabID)
            XCTAssertTrue(visible.allSatisfy { panes.panes[$0.0]?.isLinked == true })
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(visible.allSatisfy { panes.panes[$0.0]?.isLinked == true })
        XCTAssertTrue(visible.allSatisfy { closed[$0.1]?.calls.contains("close") == false })
        // With more on screen than the limit, only the one being looked at is held besides them.
        XCTAssertLessThanOrEqual(others.filter { panes.panes[$0]?.isLinked == true }.count, 1)
        for tabID in Array(panes.panes.keys) { panes.release(tabID) }
    }

    func testAPaneOnScreenAttachesOnceItsServerAnswersAgain() async throws {
        let panes = RemotePanes()
        panes.listingInterval = .milliseconds(20)
        var reachable = false
        let session = UUID()
        panes.connect(localServerID: "mac", makeServer: { [mine, listing = try listed(session)] _ in
            guard reachable else { throw RemoteError.offline }
            return .init(channel: { _ in FakeChannel() }, clientID: mine, launch: { _ in UUID() }, stop: { _ in },
                         sessions: { [listing] })
        }, closing: {})
        panes.update(servers: servers())
        let shown = pane(), hidden = pane()
        var interrupted = 0, hiddenCleared = false
        shown.onEvent = { if case .transportInterrupted = $0 { interrupted += 1 } }
        hidden.onEvent = { if case .transportAttached = $0 { hiddenCleared = true } }
        let window = window()
        window.contentView?.addSubview(shown.terminalView())
        panes.add(shown, tabID: TabID(), serverID: "linux", session: session)
        let hiddenID = TabID()
        panes.add(hidden, tabID: hiddenID, serverID: "linux", session: session)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(interrupted, 1, "an outage is announced once, however often it is asked after")
        XCTAssertFalse(shown.isLinked)
        guard case .paused = hidden.state.phase else { return XCTFail("\(hidden.state.phase)") }

        // Fill the server's connections so that the hidden pane stays without one.
        var others: [TabID] = []
        reachable = true
        for _ in 0..<RemotePanes.attachedPerServer {
            let tabID = TabID()
            let other = pane()
            panes.add(other, tabID: tabID, serverID: "linux", session: UUID())
            window.contentView?.addSubview(other.terminalView())
            others.append(tabID)
        }

        try await wait("attached") { shown.isLinked }
        try await wait("no longer unreachable") { hiddenCleared }
        XCTAssertEqual(hidden.state.phase, .connecting)
        for tabID in Array(panes.panes.keys) { panes.release(tabID) }
    }

    func testAServerThatDoesNotAnswerHoldsUpNoOther() async throws {
        let panes = RemotePanes()
        panes.listingInterval = .milliseconds(20)
        panes.listingLimit = .milliseconds(300)
        let session = UUID()
        let listing = try listed(session, #","directory":"/srv/app""#)
        var asked = 0
        panes.connect(localServerID: "mac", makeServer: { [mine] server in
            .init(channel: { _ in FakeChannel() }, clientID: mine, launch: { _ in UUID() }, stop: { _ in },
                  sessions: {
                      guard server.id == "stuck" else { asked += 1; return [listing] }
                      // Never returns, and does not notice being cancelled.
                      return await withUnsafeContinuation { (_: UnsafeContinuation<[AccountSession], Never>) in }
                  })
        }, closing: {})
        panes.update(servers: servers() + [.init(id: "stuck", name: "Asleep", platform: "linux", signingKey: "")])
        var directory: URL?, interrupted = 0
        let stuck = (0..<RemotePanes.attachedPerServer + 1).map { _ in pane() }
        for pane in stuck { panes.add(pane, tabID: TabID(), serverID: "stuck", session: UUID()) }
        let last = stuck[RemotePanes.attachedPerServer]
        last.onEvent = { if case .transportInterrupted = $0 { interrupted += 1 } }
        let good = pane()
        good.onEvent = { if case .workingDirectoryChanged(let url) = $0 { directory = url } }
        panes.add(good, tabID: TabID(), serverID: "linux", session: session)

        try await wait("the answering server's list") { directory?.path == "/srv/app" && asked > 3 }
        XCTAssertEqual(interrupted, 0)
        try await wait("the silent one times out") { interrupted == 1 }
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(interrupted, 1)
        for tabID in Array(panes.panes.keys) { panes.release(tabID) }
    }

    func testAServersPaneIsATerminalOfTheAppWithTheSameStatusAndClosing() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // No engine: this Mac can start no shell, and another server's pane needs none.
        let model = try AppModel(channel: .development, applicationSupportDirectory: directory,
                                 terminalEngine: nil, isApplicationActive: { false })
        let session = UUID()
        let stopped = Stopped()
        let listed = try JSONDecoder().decode(AccountSession.self, from: Data(
            #"{"id":"\#(session.uuidString)","running":true,"directory":"/srv/app","agent":"claude","agentState":"awaitingInput"}"#.utf8))
        model.remotePanes.listingInterval = .milliseconds(20)
        model.remotePanes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { _ in FakeChannel() }, clientID: mine, launch: { _ in session },
                  stop: { stopped.add($0) }, sessions: { [listed] })
        }, closing: {})
        model.remotePanes.update(servers: servers())
        let workspaceID = model.store.selectedWorkspaceID
        let groupID = model.store.selectedWorkspace.focusedTabGroupID

        model.open(.terminal, onOtherServer: "linux", at: .tab(workspaceID, groupID), directory: nil)

        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(condition())
        }
        try await wait { model.store.selectedWorkspace.selectedTab?.serverID == "linux" }
        let tab = try XCTUnwrap(model.store.selectedWorkspace.selectedTab)
        let terminal = try XCTUnwrap(tab.terminalSession)
        XCTAssertTrue(model.terminalSession(for: terminal.id) is RemoteTerminalSession)
        try await wait { model.agentAttention[tab.id] == .awaitingInput }
        try await wait {
            model.store.selectedWorkspace.tab(id: tab.id)?.terminalSession?.workingDirectory?.path == "/srv/app"
        }
        XCTAssertEqual(model.updateRestartBlockingAgentCount, 0)

        model.closeTab(tab.id)
        try await wait { stopped.all == [session] }
        XCTAssertNil(model.terminalSession(for: terminal.id))
        XCTAssertNil(model.remotePanes.panes[tab.id])
    }
}

private final class Stopped: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [UUID] = []
    var all: [UUID] { lock.withLock { held } }
    func add(_ id: UUID) { lock.withLock { held.append(id) } }
}
