import AppKit
import Foundation
import MyTermCore
@testable import MyTermRemote
@testable import SwiftTerm
import XCTest
@testable import MyTermPlatform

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

private final class Uploads: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [Data] = []
    var all: [Data] { lock.withLock { held } }
    func add(_ data: Data) { lock.withLock { held.append(data) } }
}

@MainActor
final class RemoteTerminalSessionTests: XCTestCase {
    private let mine = UUID()
    private var events: [TerminalSessionEvent] = []
    private let uploads = Uploads()

    /// A 20 by 6 screen reading "link", as the server writes it.
    static let checkpoint = Data(base64Encoded: [
        "eyJwZW5kaW5nIjpbXSwic2VxdWVuY2UiOjEsInN0YXRlIjp7ImFsdGVybmF0ZSI6eyJjdXJzb3IiOlswLDBdLCJkZWZhdWx0U2F2",
        "ZWRZIjowLCJmaXJzdFdyYXBwZWQiOmZhbHNlLCJsaW5lcyI6W3siY2VsbHMiOiIiLCJpbWFnZXMiOltdLCJ3aWR0aCI6MjAsIndy",
        "YXBwZWQiOmZhbHNlfSx7ImNlbGxzIjoiIiwiaW1hZ2VzIjpbXSwid2lkdGgiOjIwLCJ3cmFwcGVkIjpmYWxzZX0seyJjZWxscyI6",
        "IiIsImltYWdlcyI6W10sIndpZHRoIjoyMCwid3JhcHBlZCI6ZmFsc2V9LHsiY2VsbHMiOiIiLCJpbWFnZXMiOltdLCJ3aWR0aCI6",
        "MjAsIndyYXBwZWQiOmZhbHNlfSx7ImNlbGxzIjoiIiwiaW1hZ2VzIjpbXSwid2lkdGgiOjIwLCJ3cmFwcGVkIjpmYWxzZX0seyJj",
        "ZWxscyI6IiIsImltYWdlcyI6W10sIndpZHRoIjoyMCwid3JhcHBlZCI6ZmFsc2V9XSwibWFyZ2lucyI6WzAsNiwwLDIwXSwic2F2",
        "ZWQiOm51bGx9LCJhbHRlcm5hdGVBY3RpdmUiOmZhbHNlLCJhdHRyaWJ1dGVzIjpbeyJiZyI6WzIsMCwwLDBdLCJmZyI6WzIsMCww",
        "LDBdLCJsaW5rIjoiaWQ9dG9vbC0xOnNvdXJjZT1hZ2VudDtodHRwczovL2V4YW1wbGUudGVzdC9hO2IiLCJzdHlsZSI6MCwidW5k",
        "ZXJsaW5lIjowLCJ1bmRlcmxpbmVDb2xvciI6WzIsMCwwLDBdfV0sImNlbGxQaXhlbHMiOls5LDE2XSwiY29sdW1ucyI6MjAsImN1",
        "cnNvciI6WzQsMF0sImN1cnNvclN0eWxlIjowLCJkaXJlY3RvcnkiOm51bGwsImdyYXBoaWNzIjpbXSwiaWNvblRpdGxlIjpudWxs",
        "LCJrZXlib2FyZCI6W3siZmxhZ3MiOjAsInN0YWNrIjpbXX0seyJmbGFncyI6MCwic3RhY2siOltdfV0sImtpdHR5Ijp7ImltYWdl",
        "cyI6W10sIm5leHRJbWFnZUlkIjoxLCJuZXh0UGxhY2VtZW50SWQiOjEsIm51bWJlcnMiOltdLCJwZW5kaW5nQ29tbWFuZHMiOltd",
        "LCJwbGFjZW1lbnRCdWZmZXJzIjpbXSwicmVsYXRpdmVSZXNvdXJjZXMiOltdfSwibGFzdFN0b3JhZ2UiOltbMywwLDIwLDZdLG51",
        "bGxdLCJtYXJnaW5zIjpbMCw2LDAsMjBdLCJtb2RlcyI6eyJhcHBsaWNhdGlvbkN1cnNvciI6ZmFsc2UsImFwcGxpY2F0aW9uS2V5",
        "cGFkIjpmYWxzZSwiY3Vyc29ySGlkZGVuIjpmYWxzZSwiZm9jdXMiOmZhbHNlLCJpbnNlcnQiOmZhbHNlLCJtYXJnaW4iOmZhbHNl",
        "LCJtb3VzZSI6MCwibW91c2VQcm90b2NvbCI6MCwibmV3bGluZSI6ZmFsc2UsIm9yaWdpbiI6ZmFsc2UsInBhc3RlIjpmYWxzZSwi",
        "cmV2ZXJzZVdyYXAiOmZhbHNlLCJ3cmFwIjp0cnVlfSwibm9ybWFsIjp7ImN1cnNvciI6WzAsMF0sImRlZmF1bHRTYXZlZFkiOjAs",
        "ImZpcnN0V3JhcHBlZCI6ZmFsc2UsImxpbmVzIjpbeyJjZWxscyI6IkFBQUFBUUFBQUFBQkFBQUFBV3dBQVFBQkFBQUFBQUVBQUFB",
        "QmFRQUNBQUVBQUFBQUFRQUFBQUZ1QUFNQUFRQUFBQUFCQUFBQUFXc0FCQUFCQUFBQUFBRUFBQUFCSUE9PSIsImltYWdlcyI6W10s",
        "IndpZHRoIjoyMCwid3JhcHBlZCI6ZmFsc2V9LHsiY2VsbHMiOiIiLCJpbWFnZXMiOltdLCJ3aWR0aCI6MjAsIndyYXBwZWQiOmZh",
        "bHNlfSx7ImNlbGxzIjoiIiwiaW1hZ2VzIjpbXSwid2lkdGgiOjIwLCJ3cmFwcGVkIjpmYWxzZX0seyJjZWxscyI6IiIsImltYWdl",
        "cyI6W10sIndpZHRoIjoyMCwid3JhcHBlZCI6ZmFsc2V9LHsiY2VsbHMiOiIiLCJpbWFnZXMiOltdLCJ3aWR0aCI6MjAsIndyYXBw",
        "ZWQiOmZhbHNlfSx7ImNlbGxzIjoiIiwiaW1hZ2VzIjpbXSwid2lkdGgiOjIwLCJ3cmFwcGVkIjpmYWxzZX1dLCJtYXJnaW5zIjpb",
        "MCw2LDAsMjBdLCJzYXZlZCI6bnVsbH0sIm9taXR0ZWRTY3JvbGxiYWNrTGluZXMiOjAsInBlbiI6eyJiZyI6WzIsMCwwLDBdLCJm",
        "ZyI6WzIsMCwwLDBdLCJsaW5rIjpudWxsLCJzdHlsZSI6MCwidW5kZXJsaW5lIjowLCJ1bmRlcmxpbmVDb2xvciI6WzIsMCwwLDBd",
        "fSwicm93cyI6Niwic2Nyb2xsYmFjayI6NTAwMCwidGFiV2lkdGgiOjgsInRhYnMiOlt0cnVlLGZhbHNlLGZhbHNlLGZhbHNlLGZh",
        "bHNlLGZhbHNlLGZhbHNlLGZhbHNlLHRydWUsZmFsc2UsZmFsc2UsZmFsc2UsZmFsc2UsZmFsc2UsZmFsc2UsZmFsc2UsdHJ1ZSxm",
        "YWxzZSxmYWxzZSxmYWxzZV0sInRpdGxlIjoid2V6dGVybSIsIndyYXBOZXh0IjpmYWxzZX0sInZlcnNpb24iOjN9"
    ].joined())

    private func controller(_ owner: UUID?, connected: Bool = true) -> NativeTerminalWire.Controller {
        .init(owner: owner, revision: 1, ownerConnected: connected)
    }

    private func attachment(owner: UUID?, shell: UInt32 = 1) throws -> AccountTerminal.Event {
        .attached(.init(shellPID: shell, controller: controller(owner, connected: owner != nil),
                        checkpoint: try XCTUnwrap(Self.checkpoint), checkpointSequence: 1))
    }

    private func makeSession(pasteboard: NSPasteboard = .general) -> (RemoteTerminalSession, FakeChannel) {
        let session = RemoteTerminalSession(serverName: "Linux box", runtimeConfiguration: .init(),
                                            pasteboard: pasteboard)
        session.terminal.frame = NSRect(x: 0, y: 0, width: 640, height: 384)
        session.onEvent = { [weak self] in self?.events.append($0) }
        let channel = FakeChannel()
        session.connect(RemoteTerminalLink(channel: channel, clientID: mine) { [uploads] data in
            uploads.add(data)
            return "/srv/server images/shot.png"
        })
        return (session, channel)
    }

    private func wait(_ what: String = "", until condition: () -> Bool,
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what, file: file, line: line)
    }

    private func attached(owner: UUID? = nil, pasteboard: NSPasteboard = .general)
        async throws -> (RemoteTerminalSession, FakeChannel) {
        let (session, channel) = makeSession(pasteboard: pasteboard)
        channel.send(try attachment(owner: owner))
        try await wait("attach") { session.isTransportAttached }
        channel.send(.control(controller(owner ?? mine), rejected: false))
        try await wait("control") { session.state.hasControl == (owner == nil || owner == mine) }
        return (session, channel)
    }

    func testGivingTheConnectionUpKeepsTheShellAndShowsTheServersScreenAgain() async throws {
        let (session, channel) = try await attached()
        events = []

        session.yieldConnection()

        XCTAssertFalse(session.isLinked)
        XCTAssertTrue(session.wantsLink)
        XCTAssertTrue(session.isRunning)
        XCTAssertTrue(session.searchableText(maximumCharacters: 1_000).contains("link"), "the screen stays")
        try await wait("closed") { channel.calls.contains("close") }
        XCTAssertFalse(events.contains { if case .transportInterrupted = $0 { true } else { false } })

        let next = FakeChannel()
        session.connect(RemoteTerminalLink(channel: next, clientID: mine) { _ in "" })
        next.send(try attachment(owner: nil))
        try await wait("attached again") { session.isTransportAttached }
        XCTAssertTrue(next.calls.contains("ack 1"), "the server's current screen was taken in")
    }

    func testAScreenThatCannotBeShownIsAskedForAgainAndThenSaidPlainly() async throws {
        let (session, first) = makeSession()
        var delays: [Int] = []
        session.screenRetryDelay = { delays.append($0); return .milliseconds(20) }
        var channels = [first]
        session.onNeedsLink = { [mine] in
            let channel = FakeChannel()
            channels.append(channel)
            session.connect(RemoteTerminalLink(channel: channel, clientID: mine) { _ in "" })
        }
        let broken = AccountTerminal.Event.attached(.init(
            shellPID: 1, controller: controller(nil, connected: false),
            checkpoint: Data("not a screen".utf8), checkpointSequence: 1))

        for attempt in 1...3 {
            try await wait("attempt \(attempt)") { channels.count == attempt && session.isLinked }
            channels[attempt - 1].send(broken)
            try await wait("dropped \(attempt)") { channels[attempt - 1].calls.contains("close") }
        }

        XCTAssertEqual(delays, [0, 1])
        XCTAssertFalse(session.isLinked)
        XCTAssertFalse(session.wantsLink, "no more tries until someone looks again")
        guard case .paused(let message) = session.state.phase else { return XCTFail("\(session.state.phase)") }
        XCTAssertTrue(message.contains("could not be shown"), message)
        XCTAssertTrue(events.contains {
            if case .runtimeOperationFailed = $0 { true } else { false }
        })
    }

    func testAnAttachmentWithoutAScreenIsReplaced() async throws {
        let (session, channel) = makeSession()
        session.screenRetryDelay = { _ in .milliseconds(20) }
        var retried = false
        session.onNeedsLink = { retried = true }

        channel.send(.attached(.init(shellPID: 1, controller: controller(nil, connected: false),
                                     checkpoint: nil, checkpointSequence: nil)))

        try await wait("another is asked for") { retried }
        XCTAssertFalse(session.isLinked)
        XCTAssertTrue(session.wantsLink)
    }

    func testAPictureSentWithTextIsUploadedAndItsPathOnTheServerTyped() async throws {
        let (session, channel) = try await attached()

        try await session.insert(image: Data([9])) { "see \($0)" }

        XCTAssertEqual(uploads.all, [Data([9])])
        try await wait("typed") { channel.calls.contains("input see /srv/server images/shot.png") }
    }

    func testTheFirstCommandIsTypedOnceWhenThisMacHasControl() async throws {
        let (session, channel) = makeSession()
        session.firstCommand = "claude --resume abc"
        channel.send(try attachment(owner: nil))
        channel.send(.control(controller(mine), rejected: false))
        channel.send(.control(controller(mine), rejected: false))
        try await wait("typed") { channel.calls.contains("input claude --resume abc\r") }
        XCTAssertNil(session.firstCommand)
        XCTAssertEqual(channel.calls.filter { $0.hasPrefix("input ") }.count, 1)
    }

    func testControlIsNeverTakenFromADeviceThatIsUsingIt() {
        XCTAssertTrue(RemotePaneState.takesControl(from: controller(nil, connected: false), clientID: mine))
        XCTAssertTrue(RemotePaneState.takesControl(from: controller(UUID(), connected: false), clientID: mine))
        XCTAssertFalse(RemotePaneState.takesControl(from: controller(UUID()), clientID: mine))
    }

    func testAttachingShowsTheServersScreenAndFindSearchesIt() async throws {
        let (session, channel) = try await attached()
        try await wait("control request") { channel.calls.contains("control true") }

        XCTAssertEqual(channel.calls.first, "ack 1")
        XCTAssertTrue(events.contains(.transportAttached))
        XCTAssertTrue(session.searchableText(maximumCharacters: 1_000).contains("link"))
        let before = session.terminal.subviews.count
        session.showFind()
        XCTAssertGreaterThan(session.terminal.subviews.count, before)
    }

    func testClickedPathsAndLinksAreTheServersAndNeverLookedUpHere() async throws {
        let (session, _) = try await attached()
        session.terminal.currentWorkingDirectory = URL(fileURLWithPath: "/srv/project")
        events = []

        for link in ["src/no-such-file-here.rs", "/srv/project/readme", "http://localhost:3000/a"] {
            session.terminal.requestOpenLink(source: session.terminal, link: link, params: [:])
        }

        XCTAssertEqual(events, [
            .openRemotePath("src/no-such-file-here.rs", directory: "/srv/project"),
            .openRemotePath("/srv/project/readme", directory: "/srv/project"),
            .openURL(try XCTUnwrap(URL(string: "http://localhost:3000/a"))),
        ])
    }

    func testTypingAndResizingGoToTheServerOnlyWithControl() async throws {
        let (session, channel) = try await attached(owner: UUID())
        session.terminal.send(source: session.terminal, data: Array("no".utf8)[...])
        session.terminal.setFrameSize(NSSize(width: 320, height: 200))
        channel.send(.control(controller(mine), rejected: false))
        try await wait("resize") { channel.calls.contains { $0.hasPrefix("resize") } }
        session.terminal.send(source: session.terminal, data: Array("yes".utf8)[...])
        try await wait("input") { channel.calls.contains("input yes") }
        XCTAssertFalse(channel.calls.contains("input no"))

        let resizes = channel.calls.filter { $0.hasPrefix("resize") }.count
        session.terminal.setFrameSize(NSSize(width: 900, height: 600))
        try await wait("second resize") { channel.calls.filter { $0.hasPrefix("resize") }.count > resizes }
        session.detach()
        try await wait("close") { channel.calls.last == "close" }
    }

    func testFontAndThemeApplyAsToALocalTerminal() async throws {
        let (session, channel) = try await attached()
        let resizes = channel.calls.filter { $0.hasPrefix("resize") }.count

        session.apply(runtimeConfiguration: .init(
            fontSize: 24,
            appearance: .init(background: .init(red: 0, green: 0, blue: 0))))

        XCTAssertEqual(session.terminal.font.pointSize, 24)
        XCTAssertEqual(session.terminal.nativeBackgroundColor.usingColorSpace(.sRGB)?.redComponent, 0)
        try await wait("new grid") { channel.calls.filter { $0.hasPrefix("resize") }.count > resizes }
    }

    func testAPastedImageIsUploadedAndItsPathTyped() async throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("myterm-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
        pasteboard.clearContents()
        pasteboard.setData(png, forType: .png)
        let (session, channel) = try await attached(pasteboard: pasteboard)

        session.terminal.paste(self)

        try await wait("path typed") { channel.calls.contains("input /srv/server\\ images/shot.png ") }
        XCTAssertEqual(uploads.all, [png])
    }

    func testALostServerPausesThePaneAndItReattaches() async throws {
        let (session, channel) = try await attached()
        events = []

        channel.send(.reconnecting("timed out"))
        try await wait("paused") { !session.isTransportAttached }
        XCTAssertEqual(events, [.transportInterrupted("Paused: Linux box is not reachable. timed out")])
        XCTAssertFalse(session.terminal.acceptsUserInput)
        XCTAssertTrue(session.isRunning)

        channel.send(try attachment(owner: mine))
        try await wait("back") { session.isTransportAttached }
        XCTAssertTrue(events.contains(.transportAttached))
        XCTAssertTrue(session.terminal.acceptsUserInput)

        channel.send(.ended("The shell exited."))
        try await wait("ended") { !session.isRunning }
        XCTAssertEqual(events.suffix(2), [.runtimeNotice("The shell exited."), .processTerminated(exitCode: nil)])
    }

    func testAgentStatusComesFromTheOutputAndFromTheServersList() async throws {
        let (session, channel) = try await attached()
        events = []
        channel.send(.output(Data("\u{1b}]7337;agent=claude;event=working\u{7}".utf8)))
        try await wait("marker") {
            events.contains { if case .agentActivity(let report) = $0 { report.activity == .working } else { false } }
        }

        func listing(_ state: AccountSession.AgentState?) throws -> AccountSession {
            let json: [String: Any] = ["id": UUID().uuidString, "running": true, "directory": "/srv/project",
                                       "agent": state == nil ? NSNull() : "claude" as Any,
                                       "agentState": state?.rawValue ?? NSNull() as Any]
            return try JSONDecoder().decode(AccountSession.self, from: JSONSerialization.data(withJSONObject: json))
        }
        events = []
        session.apply(listing: try listing(.working))
        XCTAssertEqual(events, [
            .workingDirectoryChanged(URL(fileURLWithPath: "/srv/project").standardizedFileURL),
            .serverAgentStatus(.init(agent: "claude", activity: .working), isRestoration: true),
        ])
        // Attached, the output says what changes.
        events = []
        session.apply(listing: try listing(.idle))
        XCTAssertEqual(events, [])

        session.disconnect()
        session.apply(listing: try listing(.working))
        events = []
        session.apply(listing: try listing(.awaitingInput))
        session.apply(listing: try listing(.finished))
        XCTAssertEqual(events, [
            .serverAgentStatus(.init(agent: "claude", activity: .awaitingInput), isRestoration: false),
            .serverAgentStatus(.init(agent: "claude", activity: .finished), isRestoration: false),
        ])
    }

    func testATurnThatEndedBeforeThePaneOpenedIsNotNews() throws {
        let (session, _) = makeSession()
        events = []
        session.apply(listing: try JSONDecoder().decode(AccountSession.self, from: Data(
            #"{"id":"a","running":true,"agent":"claude","agentState":"finished"}"#.utf8)))
        XCTAssertEqual(events, [.serverAgentStatus(.init(agent: "claude", activity: .ready), isRestoration: true)])
    }

    func testTheServersListSaysWhatClosingWouldInterrupt() throws {
        let (session, _) = makeSession()
        XCTAssertNil(session.activeForegroundProcessName)
        session.apply(listing: try JSONDecoder().decode(AccountSession.self, from: Data(
            #"{"id":"a","running":true,"process":"vim"}"#.utf8)))
        XCTAssertEqual(session.activeForegroundProcessName, "vim")
        session.apply(listing: try JSONDecoder().decode(AccountSession.self, from: Data(
            #"{"id":"a","running":true,"process":null}"#.utf8)))
        XCTAssertNil(session.activeForegroundProcessName)
    }

    func testAKeyTypedWhileAnotherDeviceHoldsControlTakesItAndIsSentOnce() async throws {
        let key = AutomaticRemoteControl.settingKey
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let (session, channel) = try await attached(owner: UUID())
        let press = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))

        XCTAssertEqual(session.terminal.onKeyWithoutControl?(press), true)
        try await wait("asks") { channel.calls.contains("control true") }
        XCTAssertFalse(channel.calls.contains { $0.hasPrefix("input") })
        channel.send(.control(controller(mine), rejected: false))

        try await wait("sent") { channel.calls.contains("input a") }
        XCTAssertEqual(channel.calls.filter { $0 == "input a" }.count, 1)
    }

    private var inputWarnings: Int {
        events.filter { if case .runtimeNotice(UncertainInput.message) = $0 { true } else { false } }.count
    }

    /// Types a key, drops the connection and brings it back, and answers how often that was warned of.
    private func warnings(answered: Bool = false, typed: Bool = true, shell: UInt32,
                          grace: Duration = .seconds(5)) async throws -> Int {
        events = []
        let (session, channel) = makeSession()
        session.reconnectNoticeGrace = grace
        channel.send(try attachment(owner: mine))
        // The screen is acknowledged before control is granted, and keys typed in between are dropped.
        try await wait("attached") { session.state.hasControl && channel.calls.contains("ack 1") }
        if typed {
            session.terminal.onPersistentInput?(Data("l".utf8))
            try await wait("sent") { channel.calls.contains("input l") }
        }
        if answered {
            channel.send(.output(Data("l".utf8)))
            try await wait("echoed") { session.contentSnapshot(maximumCharacters: 100).contains("l") }
            try await Task.sleep(for: .milliseconds(20))
        }
        channel.send(.reconnecting("gone"))
        channel.send(try attachment(owner: mine, shell: shell))
        try await wait("attached again") {
            session.state.hasControl && channel.calls.filter { $0 == "ack 1" }.count == 2
        }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(channel.calls.filter { $0 == "input l" }.count, typed ? 1 : 0, "nothing is sent again")
        session.disconnect()
        return inputWarnings
    }

    func testInputNobodyAnsweredIsWarnedOfWhenTheShellIsNotTheSame() async throws {
        let count = try await warnings(shell: 2)
        XCTAssertEqual(count, 1)
    }

    func testTheSameShellBackAtOnceIsNotWarnedOf() async throws {
        let count = try await warnings(shell: 1)
        XCTAssertEqual(count, 0)
    }

    func testTheSameShellBackAfterTheGraceIsWarnedOf() async throws {
        let count = try await warnings(shell: 1, grace: .zero)
        XCTAssertEqual(count, 1)
    }

    func testAnsweredInputOrNoneAtAllIsNeverWarnedOf() async throws {
        let answered = try await warnings(answered: true, shell: 2, grace: .zero)
        XCTAssertEqual(answered, 0)
        let untyped = try await warnings(typed: false, shell: 2, grace: .zero)
        XCTAssertEqual(untyped, 0)
    }

    func testTheRuleSharedWithThisMacsTerminals() {
        XCTAssertTrue(UncertainInput.isWorthSaying(shellChanged: true, gapWasNoticeable: false))
        XCTAssertTrue(UncertainInput.isWorthSaying(shellChanged: false, gapWasNoticeable: true))
        XCTAssertFalse(UncertainInput.isWorthSaying(shellChanged: false, gapWasNoticeable: false))
    }
}
