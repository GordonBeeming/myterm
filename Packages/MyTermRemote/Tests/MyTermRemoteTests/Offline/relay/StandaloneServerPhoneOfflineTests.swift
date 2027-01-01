#if os(macOS)
import CryptoKit
import Foundation
import Testing
@testable import MyTermRemote

private let environment = ProcessInfo.processInfo.environment

/// An update through the manager with one idle terminal and one busy one. The idle one moves to
/// the new version's session owner with its screen; the busy one keeps running and moves later.
/// `printf` stands in for the shell integration that marks an empty prompt.
private func updateWithTerminalsOpen(_ phone: StandalonePhone, run: StandaloneRun, newer: String) async throws {
    let idleID = try await phone.link.launch(.init(shell: "/bin/sh"))
    let busyID = try await phone.link.launch(.init(shell: "/bin/sh"))
    let idle = try await EndToEndScreen.open(phone.link.terminal(session: idleID))
    let busy = try await EndToEndScreen.open(phone.link.terminal(session: busyID))
    // What MyTerm's zsh integration says around a command. A line only counts as sent with Return.
    let started = #"printf '\033]7339;busy\007'"#
    let mark = #"printf '\033]7339;prompt\007'"#
    try await idle.run("\(started); echo keep-$((6*6)); echo old-$PPID-end; \(mark)\r", expecting: "keep-36")
    let idleOwner = try await idle.match("old-([0-9]+)-end")
    try await busy.run("\(started); echo was-$PPID-end; sleep 100; echo done-$((2+2)); \(mark)\r", expecting: "was-")
    let busyOwner = try await busy.match("was-([0-9]+)-end")

    try run.update(newer)
    print("STANDALONE update: the manager updated the server with terminals open")

    let movedTo = try await ownerAfterMove(idle, from: idleOwner, "idle")
    #expect(movedTo != idleOwner, "the idle terminal stayed with the old session owner")
    // The server restarting and then the move each attach the screen again, and what an attachment
    // holds is noted just before it is counted: the moved session's is just before the second count.
    let moved = await idle.between("reattached 1", and: "reattached 2")
    // The command's echo says keep-$((6*6)), so this is only there as what it printed.
    #expect(moved.contains("keep-36"), "the moved terminal lost its screen: \(moved.suffix(300))")
    print("STANDALONE update: the idle terminal is with the new session owner and kept its screen")

    // Printed only if the program was left to finish: a moved shell would have lost it.
    try await patiently(busy, "done-4", for: .seconds(120))
    let busyTo = try await ownerAfterMove(busy, from: busyOwner, "busy")
    #expect(busyTo != busyOwner && busyTo == movedTo, "the busy terminal did not follow once it was idle")
    print("STANDALONE update: the busy terminal finished and then moved")

    try run.launchctl("shutdown")
    run.stopStrays()
    try? FileManager.default.removeItem(atPath: run.runtime)
    try run.launchctl("login")
    let deadline = ContinuousClock.now.advanced(by: .seconds(60))
    while !(try await phone.isReachable()) {
        try #require(ContinuousClock.now < deadline, "the updated server did not come back")
        try await Task.sleep(for: .seconds(1))
    }
    let after = try await EndToEndScreen.open(phone.link.terminal(session: idleID))
    try await after.run("echo boot-$PPID-end\n", expecting: "boot-")
    let only = try await after.match("boot-([0-9]+)-end")
    let other = try await EndToEndScreen.open(phone.link.terminal(session: busyID))
    try await other.run("echo boot-$PPID-end\n", expecting: "boot-")
    #expect(try await other.match("boot-([0-9]+)-end") == only, "more than one session owner after a restart")
    print("STANDALONE update: after a restart one session owner has both terminals")
}

/// The shell's parent once it is no longer `owner`. A terminal only moves after half a minute
/// without input, so asking more often than that would keep it where it is.
private func ownerAfterMove(_ screen: EndToEndScreen, from owner: String, _ tag: String) async throws -> String {
    var found = owner
    for attempt in 1...4 where found == owner {
        try await Task.sleep(for: .seconds(45))
        let mark = "\(tag)\(attempt)"
        try await screen.type("printf '\\033]7339;busy\\007'; echo \(mark)-$PPID-end; printf '\\033]7339;prompt\\007'\r")
        found = try await screen.match("\(mark)-([0-9]+)-end")
    }
    return found
}

private func patiently(_ screen: EndToEndScreen, _ expected: String, for limit: Duration) async throws {
    let deadline = ContinuousClock.now.advanced(by: limit)
    while true {
        do {
            return try await screen.wait(for: expected)
        } catch {
            guard ContinuousClock.now < deadline else { throw error }
        }
    }
}

private struct StandaloneRun {
    let relayOrigin, relayHTTP, manager, instance, runtime, folder: String

    init() throws {
        func value(_ name: String) throws -> String {
            guard let value = environment["MYTERM_STANDALONE_" + name], !value.isEmpty else {
                throw EndToEndFailure(description: "MYTERM_STANDALONE_\(name) is not set")
            }
            return value
        }
        relayOrigin = try value("RELAY_ORIGIN")
        relayHTTP = try value("RELAY_HTTP")
        manager = try value("MANAGER")
        instance = try value("INSTANCE")
        runtime = try value("RUNTIME")
        folder = try value("FOLDER")
    }

    /// `MyTermServerManager account approve`, typing the code as a person would.
    func approve(_ requestID: String, code: String) async throws {
        try await Task.detached {
            try Self.execute(manager, ["account", "approve", requestID, "--instance", instance], input: code + "\n")
        }.value
    }

    /// `update`, run by the new release's own manager, as the documentation has it.
    func update(_ app: String) throws {
        try Self.execute(app + "/Contents/MacOS/MyTermServerManager",
                         ["update", "--instance", instance, "--source-app", app], input: "")
    }

    func launchctl(_ command: String) throws {
        guard let path = environment["MYTERM_TEST_SERVER_LAUNCHCTL"] else {
            throw EndToEndFailure(description: "the stand-in launchctl is not set")
        }
        try Self.execute(path, [command], input: "")
    }

    /// Shells and hosts the server started are not login items, and a Mac going off ends them too.
    func stopStrays() {
        let marker = URL(fileURLWithPath: runtime).lastPathComponent
        do {
            try Self.execute("/usr/bin/pkill", ["-KILL", "-f", marker], input: "")
        } catch {
            // pkill reports finding nothing as a failure.
        }
    }

    private static func execute(_ program: String, _ arguments: [String], input: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardInput = pipe
        try process.run()
        pipe.fileHandleForWriting.write(Data(input.utf8))
        try pipe.fileHandleForWriting.close()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw EndToEndFailure(description: "\(arguments.joined(separator: " ")) exited \(process.terminationStatus)")
        }
    }
}

private struct StandalonePhone {
    let account: CloudflareRelayAccount
    let endpointKey: CloudflareRelayEndpointKey
    let server: AccountLayout.Server
    let connection: AccountRelayConnection
    let link: AccountServerClient

    static func pair(_ client: CloudflareRelayClient, relay: RelayEndpoint, control: EndToEndControl,
                     run: StandaloneRun) async throws -> StandalonePhone {
        struct SignedIn: Decodable { let callback: URL }
        let redirect = try #require(URL(string: "myterm-companion://auth/callback"))
        let attempt = try SignInAttempt(relay: relay, redirectURI: redirect)
        let address = try attempt.loginURL(deviceName: "Phone", deviceKind: "client")
        let signedIn: SignedIn = try await control.post("signin", ["url": address.absoluteString])
        let session = try await client.exchange(attempt: attempt, callback: signedIn.callback)
        let signingKey = Curve25519.Signing.PrivateKey()
        let secrets = EndToEndSecrets()
        let rendezvous = try CloudflareApprovalRendezvous(relay: client, applicant: session,
            signingKey: signingKey, agreementKey: P256.KeyAgreement.PrivateKey())
        try await rendezvous.publishApplicant()
        async let approval: Void = run.approve(rendezvous.rendezvousID, code: rendezvous.approvalCode.digits)
        async let completed: EnrollmentAccountBinding = {
            let approved = try await rendezvous.authenticate()
            let binding = try await rendezvous.completeAsApplicant(secrets: secrets)
            guard binding.anchor == approved.accountAnchor else { throw RemoteError.wrongPeer }
            return binding
        }()
        let (_, binding) = try await (approval, completed)

        // As the app does: the server that approved is known from the account's membership.
        let approverID = try #require(await rendezvous.preparedServerEndpointID)
        let members = try await EnrollmentMembershipStore(secrets: secrets, binding: binding,
                                                          pinnedAnchor: binding.anchor).servers()
        let approver = try #require(try members.first {
            try $0.membership == .canonical && $0.request.server.id == approverID
        })
        let encoded = try JSONDecoder().decode(String.self, from: JSONEncoder().encode(approver.request.server))
        let signing = encoded.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let server = AccountLayout.Server(id: approverID, name: approver.request.name, platform: "",
                                          signingKey: signing)
        let account = try CloudflareRelayAccount(id: session.accountId, anchor: binding.anchor)
        let endpointKey = try CloudflareRelayEndpointKey(rawRepresentation: signingKey.rawRepresentation)
        let bridge = control.base
        let connection = AccountRelayConnection(endpointKey: endpointKey, makeSocket: {
            (EndToEndSocket(client: client, account: account, key: endpointKey, bridge: bridge), {})
        })
        return StandalonePhone(account: account, endpointKey: endpointKey, server: server, connection: connection,
                               link: try AccountServerClient(connection: connection, server: server,
                                                             endpointKey: endpointKey))
    }

    /// The servers the phone would show, read from the account's encrypted layout.
    func layoutServers(relay: CloudflareRelayClient) async throws -> [AccountLayout.Server] {
        let link = link
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("standalone-\(UUID()).bin")
        defer { try? FileManager.default.removeItem(at: cache) }
        let store = AccountLayoutStore(account: account, endpointKey: endpointKey, relay: relay,
                                       key: { try await link.layoutKey() }, cache: cache)
        try await store.refresh()
        return await store.current?.servers ?? []
    }

    func isReachable() async throws -> Bool {
        do {
            return try await withThrowingTaskGroup(of: Bool.self) { group in
                group.addTask { _ = try await link.sessionIDs(); return true }
                group.addTask { try await Task.sleep(for: .seconds(5)); return false }
                let first = try await group.next() ?? false
                group.cancelAll()
                return first
            }
        } catch {
            return false
        }
    }
}

struct StandaloneServerPhoneOfflineTests {
    // Runs only under script/test_standalone_server_end_to_end.sh, which installs a server with
    // MyTermServerManager and no Mac app. The phone's steps are the companion app's.
    @Test(.enabled(if: environment["MYTERM_STANDALONE_MANAGER"] != nil), .timeLimit(.minutes(14)))
    func standaloneServerPhone() async throws {
        let run = try StandaloneRun()
        let control = try EndToEndControl(run.relayHTTP)
        EndToEndRelayProtocol.bridge.set(control.base)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EndToEndRelayProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let relay = try RelayEndpoint(try #require(URL(string: run.relayOrigin)))
        let client = CloudflareRelayClient(relay: relay, session: session)

        let phone = try await StandalonePhone.pair(client, relay: relay, control: control, run: run)
        print("STANDALONE paired: the server is \"\(phone.server.name)\", approved with account approve")

        let shell = try await phone.link.launch(.init(shell: "/bin/sh"))
        let screen = try await EndToEndScreen.open(phone.link.terminal(session: shell))
        try await screen.run("echo typed-$((6*7))\n", expecting: "typed-42")
        let chat = try await EndToEndConversation.open(phone.link, name: "Phone")
        let conversation = try await chat.create(folder: run.folder)
        try await chat.send(conversation, "please ask permission")
        let prompt = try await chat.prompt()
        try await chat.answer(conversation, prompt: prompt, choice: "allow")
        try await chat.wait(for: "You said: please ask permission")
        let listed = try await phone.layoutServers(relay: client)
        #expect(listed.contains { $0.id == phone.server.id }, "the server did not list itself for the phone")
        print("STANDALONE used: a terminal, a conversation, and the server is in the account's server list")

        // The Mac goes off: every process stops and the temporary folder is emptied. Then the person
        // logs in, and only what the login items say is started.
        await chat.close()
        try run.launchctl("shutdown")
        run.stopStrays()
        try? FileManager.default.removeItem(atPath: run.runtime)
        #expect(!(try await phone.isReachable()), "something still answered while the Mac was off")
        try run.launchctl("login")

        let again = try await EndToEndScreen.open(phone.link.terminal(session: shell))
        try await again.run("echo back-$((7*7))\n", expecting: "back-49")
        let reopened = try await EndToEndConversation.open(phone.link, name: "Phone again")
        #expect(try await reopened.list().contains(conversation))
        try await reopened.subscribe(conversation)
        try await reopened.wait(for: "You said: please ask permission")
        let mark = await reopened.mark()
        try await reopened.send(conversation, "and again")
        // The scripted agent answers this way only when it was resumed, not started afresh.
        try await reopened.wait(for: "Resumed.", after: mark)
        await reopened.close()
        print("STANDALONE restarted: the same phone reconnected with no second pairing; its shell and conversation are back")
        if let newer = environment["MYTERM_STANDALONE_UPDATE"], !newer.isEmpty {
            try await updateWithTerminalsOpen(phone, run: run, newer: newer)
        }
        await phone.connection.close()
        print("STANDALONE complete")
    }
}
#endif
