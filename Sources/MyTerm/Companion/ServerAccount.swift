import Foundation
import Observation
import os
import OSLog

/// What `enrollment adopt-account` reads from stdin. The founder seed travels only there.
struct ServerAccountAdoption: Encodable, Equatable, Sendable {
    let relayURL: String
    let accountID: String
    let anchor: String
    let authorityDirectory: String
    let founderSeed: String
    let name: String
}

/// Adds this Mac's server to an account another server holds.
struct ServerAccountJoin: Equatable, Sendable {
    let relayURL: String
    let accountID: String
    let name: String
    /// The app's own sign-in, so the person signs in once. It travels only on standard input.
    var session: Data?
    /// Whether a browser may be opened to finish. A launch or a reconnect never does.
    var interactive: Bool
}

struct ServerAccountDevice: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let kind: String
    /// The server answering the question.
    let current: Bool
}

struct ServerAccountApproval: Decodable, Equatable, Sendable {
    let device: String
    let name: String
}

struct ServerAccountError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// Runs one `myterm-server enrollment` command for the account folder and returns its output.
protocol ServerAccountCommanding: Sendable {
    func run(_ command: String, arguments: [String], input: Data?, timeout: Duration) async throws -> Data

    /// The same, telling `firstLine` what the command printed first while it is still running.
    func run(_ command: String, arguments: [String], input: Data?, timeout: Duration,
             firstLine: @escaping @Sendable (Data) -> Void) async throws -> Data
}

extension ServerAccountCommanding {
    func run(_ command: String, arguments: [String], input: Data?, timeout: Duration,
             firstLine: @escaping @Sendable (Data) -> Void) async throws -> Data {
        let output = try await run(command, arguments: arguments, input: input, timeout: timeout)
        if let line = output.split(separator: UInt8(ascii: "\n")).first { firstLine(Data(line)) }
        return output
    }
}

/// Where this Mac's server stands on joining the account.
enum ServerAccountEnrollment: Equatable, Sendable {
    case notStarted
    case adopting
    case joining
    /// Waiting for a machine on the account to approve this Mac's server.
    case awaitingApproval(AccountApprovalRequest)
    /// This Mac is on the account and its server is not yet.
    case needsJoin
    case ready(serverEndpointID: String, signingKey: String)
    case failed(String)

    var isRunning: Bool {
        switch self {
        case .adopting, .joining, .awaitingApproval: true
        case .notStarted, .needsJoin, .ready, .failed: false
        }
    }
}

/// Joins this Mac's server to the account and manages the account's devices through it.
@MainActor
@Observable
final class ServerAccountController {
    private(set) var enrollment = ServerAccountEnrollment.notStarted
    private(set) var devices: [ServerAccountDevice] = []
    private(set) var devicesError: String?
    private(set) var isApproving = false

    @ObservationIgnored private let commands: any ServerAccountCommanding
    private enum Plan: Equatable {
        case adopt(ServerAccountAdoption)
        case join(ServerAccountJoin)
    }

    @ObservationIgnored private var plan: Plan?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "server-account")
    /// Told each time this Mac's server is ready in the account.
    @ObservationIgnored private var onReady: ((_ serverEndpointID: String, _ signingKey: String) -> Void)?
    /// Where the server keeps what it shares with this app, the layout key among it.
    @ObservationIgnored let accountDirectory: URL?

    /// Told when the server could not join, in the words shown to the person.
    @ObservationIgnored var onFailure: ((String) -> Void)?
    /// Told when joining is waiting for the person to start it.
    @ObservationIgnored var onNeedsJoin: (() -> Void)?

    init(commands: any ServerAccountCommanding, accountDirectory: URL? = nil) {
        self.commands = commands
        self.accountDirectory = accountDirectory
    }

    /// Calls `action` when the server is ready, and at once if it already is.
    func whenReady(_ action: @escaping (_ serverEndpointID: String, _ signingKey: String) -> Void) {
        onReady = action
        if case .ready(let id, let key) = enrollment { action(id, key) }
    }

    var isReady: Bool {
        if case .ready = enrollment { true } else { false }
    }

    /// Safe on every launch and reconnect: both commands resume where they stopped, and a run that
    /// is under way or already finished for the same account is left alone.
    func enroll(_ request: ServerAccountAdoption) {
        begin(.adopt(request))
    }

    /// The same for a Mac whose account another server holds.
    func join(_ request: ServerAccountJoin) {
        begin(.join(request))
    }

    func retry() {
        guard plan != nil, !enrollment.isRunning else { return }
        start()
    }

    /// Stops a run under way, which a disconnect does. A finished join stays finished.
    func cancel() {
        guard enrollment.isRunning else { return }
        task?.cancel()
        enrollment = .notStarted
    }

    /// Waits for the current run, which tests use.
    func waitForEnrollment() async { await task?.value }

    private func begin(_ next: Plan) {
        if Self.account(of: next) == plan.flatMap(Self.account(of:)), enrollment.isRunning || isReady { return }
        plan = next
        start()
    }

    private static func account(of plan: Plan) -> String? {
        switch plan {
        case .adopt(let adoption): adoption.relayURL + "|" + adoption.accountID
        case .join(let join): join.relayURL + "|" + join.accountID
        }
    }

    private func start() {
        guard let plan else { return }
        let previous = task
        previous?.cancel()
        enrollment = if case .adopt = plan { .adopting } else { .joining }
        task = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.run(plan)
        }
    }

    private func run(_ plan: Plan) async {
        do {
            let output: Data
            switch plan {
            case .adopt(let adoption):
                let input = try JSONEncoder().encode(adoption)
                _ = try await commands.run("adopt-account", arguments: [], input: input, timeout: .seconds(60))
                guard !Task.isCancelled else { return }
                enrollment = .joining
                output = try await commands.run("enroll-self", arguments: [], input: nil, timeout: .seconds(180))
            case .join(let join):
                if !join.interactive {
                    guard try await serverState() == "ready" else {
                        guard !Task.isCancelled else { return }
                        enrollment = .needsJoin
                        onNeedsJoin?()
                        return
                    }
                }
                output = try await joinAccount(join)
            }
            guard !Task.isCancelled else { return }
            struct Ready: Decodable { let state: String; let serverEndpointID: String; let signingKey: String }
            // A join prints its approval request first and its result last.
            let ready = try JSONDecoder().decode(Ready.self,
                from: output.split(separator: UInt8(ascii: "\n")).last.map { Data($0) } ?? output)
            guard ready.state == "ready" else {
                throw ServerAccountError(message: "This Mac's server did not finish joining the account.")
            }
            enrollment = .ready(serverEndpointID: ready.serverEndpointID, signingKey: ready.signingKey)
            onReady?(ready.serverEndpointID, ready.signingKey)
            await refreshDevices()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            logger.error("Server enrollment failed: \(error.localizedDescription, privacy: .public)")
            enrollment = .failed(error.localizedDescription)
            onFailure?(error.localizedDescription)
        }
    }

    private func serverState() async throws -> String {
        struct Status: Decodable { let state: String }
        let output = try await commands.run("status", arguments: [], input: nil, timeout: .seconds(30))
        return try JSONDecoder().decode(Status.self, from: output).state
    }

    private func joinAccount(_ join: ServerAccountJoin) async throws -> Data {
        let asked = OSAllocatedUnfairLock(initialState: false)
        let shown: @Sendable (Data) -> Void = { [weak self] line in
            struct Request: Decodable { let requestID: String; let code: String; let expiresAt: Int64 }
            // A server already on the account prints its result instead, which is read later.
            guard let request = try? JSONDecoder().decode(Request.self, from: line) else { return }
            asked.withLock { $0 = true }
            let approval = AccountApprovalRequest(requestID: request.requestID, code: request.code,
                expiresAt: Date(timeIntervalSince1970: TimeInterval(request.expiresAt) / 1_000), name: join.name)
            Task { @MainActor [weak self] in
                guard let self, self.enrollment == .joining else { return }
                self.enrollment = .awaitingApproval(approval)
            }
        }
        let arguments = ["--relay", join.relayURL, "--name", join.name]
        // Signing in and then approving on another machine both take a person.
        let timeout = Duration.seconds(900)
        if let session = join.session {
            do {
                return try await commands.run("join-account", arguments: arguments + ["--session-stdin"],
                                              input: session, timeout: timeout, firstLine: shown)
            } catch let error as ServerAccountError where !asked.withLock({ $0 }) {
                guard join.interactive else { throw error }
                // The shared sign-in was not accepted, so the server asks for its own.
                logger.notice("The server did not take the app's sign-in: \(error.localizedDescription, privacy: .public)")
            }
        }
        return try await commands.run("join-account", arguments: arguments, input: nil,
                                      timeout: timeout, firstLine: shown)
    }

    func approve(requestID: String, code: String) async throws -> ServerAccountApproval {
        guard !isApproving else { throw ServerAccountError(message: "Another approval is still running.") }
        isApproving = true
        defer { isApproving = false }
        // The other device has to answer through the relay, so this waits as long as its request lives.
        let output = try await commands.run("approve", arguments: [requestID],
                                            input: Data((code + "\n").utf8), timeout: .seconds(300))
        let approval = try JSONDecoder().decode(ServerAccountApproval.self, from: output)
        await refreshDevices()
        return approval
    }

    func refreshDevices() async {
        do {
            let output = try await commands.run("devices", arguments: [], input: nil, timeout: .seconds(30))
            struct List: Decodable { let devices: [ServerAccountDevice] }
            devices = try JSONDecoder().decode(List.self, from: output).devices
            devicesError = nil
        } catch {
            devicesError = error.localizedDescription
        }
    }

    func remove(_ device: ServerAccountDevice) async {
        do {
            _ = try await commands.run("remove-device", arguments: [device.id], input: nil, timeout: .seconds(120))
            await refreshDevices()
        } catch {
            devicesError = error.localizedDescription
        }
    }
}

/// The bundled or selected server binary, run once per command.
struct ServerAccountProcess: ServerAccountCommanding {
    /// `server-account` beside the server's saved panes, where the server looks for it.
    let accountDirectory: URL
    let executable: @Sendable () throws -> URL

    func run(_ command: String, arguments: [String], input: Data?, timeout: Duration) async throws -> Data {
        try await run(command, arguments: arguments, input: input, timeout: timeout) { _ in }
    }

    func run(_ command: String, arguments: [String], input: Data?, timeout: Duration,
             firstLine: @escaping @Sendable (Data) -> Void) async throws -> Data {
        let process = Process()
        process.executableURL = try executable()
        process.arguments = ["enrollment", command, accountDirectory.path] + arguments
        let standardInput = Pipe()
        let standardOutput = Pipe()
        let standardError = Pipe()
        process.standardInput = standardInput
        process.standardOutput = standardOutput
        process.standardError = standardError
        let running = RunningProcess(process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try running.collect(input: input, standardInput: standardInput,
                                            output: standardOutput, error: standardError, timeout: timeout,
                                            firstLine: firstLine)
                    })
                }
            }
        } onCancel: {
            running.cancel()
        }
    }
}

private final class RunningProcess: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private var isCancelled = false
    private var didTimeOut = false

    init(_ process: Process) { self.process = process }

    func cancel() {
        lock.withLock {
            isCancelled = true
            if process.isRunning { process.terminate() }
        }
    }

    func collect(input: Data?, standardInput: Pipe, output: Pipe, error: Pipe, timeout: Duration,
                 firstLine: @Sendable (Data) -> Void) throws -> Data {
        try lock.withLock {
            guard !isCancelled else { throw CancellationError() }
            try process.run()
        }
        // A command that already exited must fail the write, not signal the app.
        _ = fcntl(standardInput.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let deadline = DispatchWorkItem { [self] in
            lock.withLock {
                guard process.isRunning else { return }
                didTimeOut = true
                process.terminate()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(Int(timeout.components.seconds)), execute: deadline)
        defer { deadline.cancel() }
        do {
            // A command that exits before reading closes the pipe; its own error says why.
            if let input { try standardInput.fileHandleForWriting.write(contentsOf: input) }
            try standardInput.fileHandleForWriting.close()
        } catch {
            Logger(subsystem: "com.gordonbeeming.myterm", category: "server-account")
                .notice("A server command did not read its input: \(error.localizedDescription, privacy: .public)")
        }
        // Both pipes drain at once, so a chatty error stream cannot stall the command.
        let errorText = OSAllocatedUnfairLock(initialState: Data())
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            let data = error.fileHandleForReading.readDataToEndOfFile()
            errorText.withLock { $0 = data }
        }
        var result = Data()
        var toldFirstLine = false
        while true {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            result.append(chunk)
            if !toldFirstLine, let end = result.firstIndex(of: UInt8(ascii: "\n")) {
                toldFirstLine = true
                firstLine(Data(result[result.startIndex..<end]))
            }
        }
        group.wait()
        process.waitUntilExit()
        let (cancelled, timedOut) = lock.withLock { (isCancelled, didTimeOut) }
        if cancelled { throw CancellationError() }
        if timedOut { throw ServerAccountError(message: "This Mac's server took too long to answer.") }
        guard process.terminationStatus == 0 else {
            // The binary names itself on every line for a log; a person reading Settings needs the sentence.
            let sentence = String(decoding: errorText.withLock { $0 }, as: UTF8.self)
                .replacingOccurrences(of: "MyTerm local terminal: ", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw ServerAccountError(message: sentence.isEmpty ? "This Mac's server could not do that." : sentence)
        }
        return result
    }
}
