import Darwin
import Foundation
import MyTermCore
import OSLog

/// A verified release failed an activation trial or was previously rejected for this instance.
public struct MacServerActivationRejection: LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// The owner provides the session fence. This journal coordinates replacement of its one
/// frontend and records enough information to retry after the installer exits unexpectedly.
struct MacServerActivation {
    struct Generation: Codable, Equatable {
        let executable: URL
        let manifest: MacServerProvenance.Manifest?

        func matches(_ path: URL?) -> Bool {
            guard let path, executable.isFileURL, path.isFileURL,
                  executable.host(percentEncoded: false)?.isEmpty != false,
                  path.host(percentEncoded: false)?.isEmpty != false else { return false }
            return MacServerFiles.samePath(executable.path, path.path)
        }
    }

    struct Owner: Codable, Equatable {
        let pid: pid_t
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    struct Live {
        let frontend: URL?
        let owner: Owner?
        /// The executable the session owner runs. Nil when the runtime cannot tell.
        var ownerExecutable: URL?
    }

    struct Runtime {
        var observe: () throws -> Live
        var ownerHasExited: (Owner) throws -> Bool
        var preflight: (Generation, Owner) throws -> Void
        var select: (Generation, Generation, Owner) throws -> Void
        var coldStart: ((Generation) throws -> Void)?
        var retireColdJobs: (Generation, Generation) throws -> Void
    }

    enum Phase: String, Codable {
        case switching, coldStarting, activated, restored, repair, retired
    }

    struct Record: Codable {
        let schema: Int
        let previous: Generation
        let candidate: Generation
        let owner: Owner?
        var phase: Phase

        var failedCandidate: MacServerProvenance.Manifest? {
            switch phase {
            case .restored, .repair, .retired: candidate.manifest
            case .switching, .coldStarting, .activated: nil
            }
        }

        var message: String {
            switch phase {
            case .switching, .coldStarting: "Resuming an interrupted server update."
            case .activated: "Server update activated. Terminal sessions reconnect automatically."
            case .restored: "The server update could not start. The previous server is serving. Retry with a compatible verified release."
            case .retired:
                owner == nil
                    ? "The interrupted update was cleared after both startup processes exited. Start the selected release or retry the update."
                    : "The interrupted update was cleared after the previous session owner exited. Start the server to use its selected release."
            case .repair:
                owner == nil
                    ? "The server update needs repair. Run stop --confirm-stop to stop the partial startup, then retry with a compatible verified release."
                    : "The server update needs repair. Keep the session owner running and retry the update with a compatible verified release."
            }
        }
    }

    let file: URL
    let uid: uid_t
    let runtime: Runtime
    let verify: (Generation) throws -> Void
    let commit: (Generation) throws -> Void

    static func checkPolicy(current: MacServerProvenance.Manifest, candidate: MacServerProvenance.Manifest,
                            automatic: Bool, automaticAllowed: Bool, pin: String?,
                            explicitChannel: UpdateCheck.Channel?) throws {
        guard !automatic || automaticAllowed && pin == nil else {
            throw MacServerError("Automatic server updates are disabled for this instance.")
        }
        guard pin == nil || pin.flatMap(AppVersion.init) == AppVersion(candidate.version) else {
            throw MacServerError("The verified release does not match the pinned version.")
        }
        guard explicitChannel == nil || explicitChannel == candidate.channel,
              current.channel == candidate.channel || !automatic && explicitChannel == candidate.channel else {
            throw MacServerError("Choose Stable or Beta explicitly before switching this server’s release channel.")
        }
        guard let old = AppVersion(current.version), let next = AppVersion(candidate.version),
              let oldBuild = UInt64(current.build), let nextBuild = UInt64(candidate.build),
              candidate == current || candidate.addsServerBundle(to: current) || next > old || next == old && nextBuild > oldBuild ||
                current.channel != candidate.channel && !automatic else {
            throw MacServerError("Choose a newer verified release. An older release can only be selected by explicitly changing channels.")
        }
    }

    func read() throws -> Record? { try Self.read(file: file, uid: uid) }

    static func read(file: URL, uid: uid_t) throws -> Record? {
        guard try MacServerFiles.exists(file) else { return nil }
        let info = try MacServerFiles.check(file, owner: uid, type: S_IFREG, forbidden: 0o077)
        guard info.st_size <= 16_384,
              let record = try? JSONDecoder().decode(Record.self, from: Data(contentsOf: file)),
              record.schema == 1 else {
            throw MacServerError("The server update journal needs repair. Preserve the session owner and installation files.")
        }
        return record
    }

    private func write(_ record: Record) throws {
        try MacServerFiles.write(JSONEncoder().encode(record), to: file, mode: 0o600)
    }

    @discardableResult
    func recover() throws -> Record? {
        guard var record = try read() else { return nil }
        guard record.phase == .switching || record.phase == .coldStarting || record.phase == .repair else { return record }
        guard let owner = record.owner else { return try recoverCold(&record) }
        let live = try? runtime.observe()
        if let live, live.owner == nil, live.frontend == nil, try runtime.ownerHasExited(owner) {
            do {
                try runtime.retireColdJobs(record.previous, record.candidate)
                record.phase = .retired
            } catch {
                recordRecoveryFailure(error, in: &record)
            }
            try write(record)
            return record
        }
        if let live, live.owner == owner, record.candidate.matches(live.frontend) {
            do {
                try verify(record.candidate)
                try runtime.preflight(record.candidate, owner)
            } catch {
                return try restore(&record)
            }
            return try finish(&record)
        }
        return try restore(&record)
    }

    func canStopForRepair(_ record: Record) throws -> Bool {
        guard record.phase == .repair, let previous = record.owner, try runtime.ownerHasExited(previous),
              let replacement = try runtime.observe().owner else { return false }
        return replacement != previous
    }

    @discardableResult
    func activate(_ candidate: Generation, replacing previous: Generation, owner: Owner) throws -> Record {
        do {
            try verify(previous)
            try verify(candidate)
            try runtime.preflight(candidate, owner)
        } catch {
            let current = try runtime.observe()
            if current.owner == owner, previous.matches(current.frontend) {
                try write(Record(schema: 1, previous: previous, candidate: candidate, owner: owner, phase: .restored))
            }
            throw error
        }
        return try switchFrontend(to: candidate, replacing: previous, owner: owner)
    }

    @discardableResult
    func repair(_ candidate: Generation, using record: Record, adoptingJournal: URL? = nil) throws -> Record {
        let live = try runtime.observe()
        guard record.phase == .repair, let owner = record.owner, live.owner == owner else {
            throw MacServerError(record.message)
        }
        let previous = record.candidate.matches(live.frontend) ? record.candidate : record.previous
        try verify(candidate)
        try runtime.preflight(candidate, owner)
        if let adoptingJournal {
            // The update now owns recovery. Move the restart record atomically so
            // a crash can never leave both journals trying to select a frontend.
            guard rename(adoptingJournal.path, file.path) == 0 else {
                throw MacServerFiles.system("adopt the interrupted server restart")
            }
            try MacServerFiles.syncDirectory(file.deletingLastPathComponent())
        }
        return try switchFrontend(to: candidate, replacing: previous, owner: owner)
    }

    func restartFrontend(_ generation: Generation, owner: Owner) throws {
        try verify(generation)
        try runtime.preflight(generation, owner)
        _ = try switchFrontend(to: generation, replacing: generation, owner: owner)
    }

    private func switchFrontend(to candidate: Generation, replacing previous: Generation, owner: Owner) throws -> Record {
        let current = try runtime.observe()
        guard current.owner == owner, previous.matches(current.frontend) || current.frontend == nil else {
            throw MacServerError("The server changed during update preparation. Check its status and retry.")
        }
        var record = Record(schema: 1, previous: previous, candidate: candidate, owner: owner, phase: .switching)
        try write(record)
        do {
            try runtime.select(candidate, previous, owner)
            let live = try runtime.observe()
            guard live.owner == owner, candidate.matches(live.frontend) else {
                throw MacServerError("The replacement frontend did not report ready.")
            }
        } catch {
            let restored = try restore(&record)
            throw MacServerError(restored.message)
        }
        return try finish(&record)
    }

    @discardableResult
    func activateCold(_ candidate: Generation, replacing previous: Generation, recoveringRetiredUpdate: Bool = false) throws -> Record {
        try verify(candidate)
        if !recoveringRetiredUpdate { try verify(previous) }
        let live = try runtime.observe()
        guard live.frontend == nil, live.owner == nil, let start = runtime.coldStart else {
            throw MacServerError("The server started during update preparation. Retry the live update.")
        }
        if recoveringRetiredUpdate { try runtime.retireColdJobs(previous, candidate) }
        var record = Record(schema: 1, previous: previous, candidate: candidate, owner: nil, phase: .coldStarting)
        try write(record)
        do {
            try start(candidate)
        } catch {
            let restored = try recoverCold(&record)
            if restored.phase == .activated { return restored }
            throw MacServerError(restored.message)
        }
        return try finish(&record)
    }

    private func recoverCold(_ record: inout Record) throws -> Record {
        do {
            let live = try runtime.observe()
            if live.owner != nil, record.candidate.matches(live.frontend), ownerRuns(record.candidate, live) {
                try verify(record.candidate)
                return try finish(&record)
            }
            if live.frontend == nil, live.owner == nil {
                try runtime.retireColdJobs(record.previous, record.candidate)
                if record.phase == .repair {
                    record.phase = .retired
                    try write(record)
                    return record
                }
            }
            guard (live.owner != nil && record.previous.matches(live.frontend)) ||
                  (live.frontend == nil && live.owner == nil),
                  let start = runtime.coldStart else { throw MacServerError(record.message) }
            try verify(record.previous)
            if live.frontend == nil { try start(record.previous) }
            try commit(record.previous)
            record.phase = .restored
        } catch {
            recordRecoveryFailure(error, in: &record)
        }
        try write(record)
        return record
    }

    /// A frontend of the candidate is only the candidate's if its owner runs the candidate too.
    /// A previous owner started from the receipt would otherwise be accepted and committed.
    func ownerRuns(_ generation: Generation, _ live: Live) -> Bool {
        live.ownerExecutable.map { generation.matches($0) } ?? true
    }

    private func recordRecoveryFailure(_ error: Error, in record: inout Record) {
        let phase = record.phase.rawValue
        Logger(subsystem: MacServerProvenance.appIdentifier, category: "server-updates")
            .error("Server update recovery failed in \(phase, privacy: .public). \(error.localizedDescription, privacy: .private)")
        record.phase = .repair
    }

    private func finish(_ record: inout Record) throws -> Record {
        try commit(record.candidate)
        record.phase = .activated
        try write(record)
        return record
    }

    private func restore(_ record: inout Record) throws -> Record {
        do {
            let live = try runtime.observe()
            guard let owner = record.owner, live.owner == owner else {
                throw MacServerError("The original session owner could not be reached.")
            }
            try verify(record.previous)
            if !record.previous.matches(live.frontend) {
                try runtime.preflight(record.previous, owner)
                try runtime.select(record.previous, record.candidate, owner)
            }
            let restored = try runtime.observe()
            guard restored.owner == owner, record.previous.matches(restored.frontend) else {
                throw MacServerError("The previous frontend did not report ready.")
            }
            try commit(record.previous)
            record.phase = .restored
        } catch {
            recordRecoveryFailure(error, in: &record)
        }
        try write(record)
        return record
    }
}
