import Darwin
import Foundation
import MyTermContinuity
import MyTermCore
import SQLite3

/// Whether the server can be switched to an older release now.
///
/// A release that knows of one session owner only cannot see the terminals another one holds, so
/// going back to it waits until they are all in one place. It reads the first conversation log only,
/// so it also cannot go back over conversations that are in the second.
public enum ServerSwitchBack {
    /// Set in the Info.plist of a release whose server serves several session owners.
    public static let severalOwnersKey = "MyTermSeveralServerOwners"

    /// The app's own restore folder, under the folder of its configuration.
    public static func bundledRestoreDirectory(configurationDirectory: URL) -> URL {
        configurationDirectory.appendingPathComponent("rust-terminal/workspaces/restore-state", isDirectory: true)
    }

    /// An app that cannot be read, or does not say, cannot.
    public static func servesSeveralOwners(app: URL) -> Bool {
        guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return info[severalOwnersKey] as? Bool == true
    }

    public enum Verdict: Equatable, Sendable {
        case goAhead
        /// Something has to finish first, or nothing could be read. Nobody can confirm past this.
        case wait(String)
        /// Conversations would be out of sight until the next update, which a person may accept.
        case confirm(hidden: Int, message: String)
    }

    /// Whether the switch can happen now. Going forward always can.
    ///
    /// - Parameter target: The app being switched to, or nil when it cannot be looked at yet.
    public static func verdict(currentVersion: String, targetVersion: String, target: URL?,
                               restoreDirectory: URL) -> Verdict {
        if let target, servesSeveralOwners(app: target) { return .goAhead }
        if isForward(from: currentVersion, to: targetVersion, restoreDirectory: restoreDirectory) { return .goAhead }
        do {
            if let reason = try split(in: restoreDirectory) { return .wait(reason) }
            return try conversations(in: restoreDirectory, targetVersion: targetVersion)
        } catch {
            return .wait("MyTerm couldn’t check what an earlier release would be unable to see, "
                + "so it hasn’t switched back. Try again later.")
        }
    }

    /// The server can have been updated past the app, so the app's own version alone does not say
    /// which way a switch goes. A server release that can't be read leaves the other checks to decide.
    private static func isForward(from currentVersion: String, to targetVersion: String,
                                  restoreDirectory: URL) -> Bool {
        guard let app = AppVersion(currentVersion), let next = AppVersion(targetVersion),
              let server = try? serverVersions(restoreDirectory: restoreDirectory) else { return false }
        let newest = server.reduce(app, max)
        // The app catching up with a server that is already there changes nothing on the server.
        return next > newest || (next == newest && newest > app)
    }

    /// The releases of the app's own server that are selected or being served.
    private static func serverVersions(restoreDirectory: URL) throws -> [AppVersion] {
        let folder = restoreDirectory.deletingLastPathComponent().appendingPathComponent("server-activation")
        var generations: [Generation?] = [try read(Generation.self, at: folder.appendingPathComponent("selected.json"))]
        if let update = try read(Activation.self, at: folder.appendingPathComponent("activation.json")) {
            switch update.phase {
            case "activated": generations.append(update.candidate)
            case "restored", "retired": generations.append(update.previous)
            default: generations += [update.previous, update.candidate]
            }
        }
        return try generations.compactMap { $0?.manifest }.map { manifest in
            guard let version = AppVersion(manifest.version) else { throw Unreadable() }
            return version
        }
    }

    /// Why the switch can't happen, or nil when it can.
    ///
    /// - Parameter accepted: How many hidden conversations a person has already agreed to. More than
    ///   that since then asks again.
    public static func refusal(currentVersion: String, targetVersion: String, target: URL?,
                               restoreDirectory: URL, accepted: Int? = nil) -> String? {
        switch verdict(currentVersion: currentVersion, targetVersion: targetVersion, target: target,
                       restoreDirectory: restoreDirectory) {
        case .goAhead: nil
        case .wait(let reason): reason
        case .confirm(let hidden, let message): hidden <= (accepted ?? 0) ? nil : message
        }
    }

    private static func conversations(in restoreDirectory: URL, targetVersion: String) throws -> Verdict {
        let folder = restoreDirectory.appendingPathComponent("conversations")
        // A move under way can have left the first log and not yet arrived in the second.
        guard let second = try Log(folder.appendingPathComponent("conversations-2.sqlite")) else { return .goAhead }
        let moving = try second.count("SELECT count(*) FROM moves")
        let hidden = try second.count("SELECT count(*) FROM conversations") + moving
        guard hidden > 0 else { return .goAhead }
        var busy = try moving + second.busy()
        if let first = try Log(folder.appendingPathComponent("conversations.sqlite")) {
            busy += try first.busy()
        }
        if busy > 0 {
            return .wait(busy == 1 ? "1 conversation is still working. Switch back when it finishes."
                : "\(busy) conversations are still working. Switch back when they finish.")
        }
        return .confirm(hidden: hidden, message: hidden == 1
            ? "1 conversation can’t be used in \(targetVersion). It stays on this Mac and comes back when you update again."
            : "\(hidden) conversations can’t be used in \(targetVersion). They stay on this Mac and come back when you update again.")
    }

    /// A conversation log, opened as a database normally is: what is newest can still be in its
    /// write-ahead log.
    private final class Log {
        private var database: OpaquePointer?

        init?(_ file: URL) throws {
            var info = stat()
            guard lstat(file.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw Unreadable()
            }
            guard sqlite3_open_v2(file.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                  sqlite3_busy_timeout(database, 3_000) == SQLITE_OK else {
                sqlite3_close(database)
                throw Unreadable()
            }
        }

        deinit { sqlite3_close(database) }

        func count(_ query: String) throws -> Int {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { throw Unreadable() }
            return Int(sqlite3_column_int64(statement, 0))
        }

        /// Conversations working, waiting for an answer, or with something still to be sent.
        func busy() throws -> Int {
            var reasons = [
                "json_extract(summary, '$.state.kind') = 'working'",
                "(json_extract(summary, '$.state.kind') = 'waiting' "
                    + "AND ifnull(json_extract(summary, '$.state.waitingFor'), '') <> 'message')",
                #"id IN (SELECT conversation FROM messages WHERE delivery <> '"delivered"')"#,
                "ifnull(json_array_length(summary, '$.state.background'), 0) > 0",
            ]
            // Logs of earlier releases lack some of the tables.
            for (table, condition) in [("open_work", ""), ("resumes", " WHERE due_ms IS NOT NULL")]
            where try count("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '\(table)'") > 0 {
                reasons.append("id IN (SELECT conversation FROM \(table)\(condition))")
            }
            return try count("SELECT count(*) FROM conversations WHERE "
                + "ifnull(json_extract(summary, '$.archived'), 0) = 0 AND (\(reasons.joined(separator: " OR ")))")
        }
    }

    /// What each owner saves about the terminals it holds, which every release writes.
    private struct Saved: Decodable {
        /// Only whether there are any, and how many, matters here.
        struct Session: Decodable {}
        let version: Int
        let sessions: [Session]
    }

    private struct Generation: Decodable {
        struct Manifest: Decodable { let version: String }
        let manifest: Manifest?
    }

    private struct Activation: Decodable {
        let phase: String
        let previous: Generation
        let candidate: Generation
    }

    private struct Owners: Decodable {
        struct Owner: Decodable { let number: Int }
        struct Move: Decodable {}
        let version: Int
        /// The first is the one new terminals go to.
        let owners: [Owner]
        let moves: [Move]
    }

    private struct Unreadable: Error {}

    /// The server's own limit: the first owner and eight numbered ones.
    private static let places = 0...8

    /// The file the owner in that place saves to, named as its socket is.
    static func savedSessions(in restoreDirectory: URL, place: Int) -> URL {
        let socket = URL(fileURLWithPath: "/" + LocalRustWorkspaceServerLocation.socketName)
        let hash = LocalRustWorkspaceServerLocation.ownerSocket(for: socket).lastPathComponent.dropFirst(".o.".count)
        return restoreDirectory.appendingPathComponent(place == 0 ? ".r.\(hash).json" : ".r.\(hash)-\(place).json")
    }

    private static func read<Value: Decodable>(_ type: Value.Type, at file: URL) throws -> Value? {
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw Unreadable()
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= 16 * 1_048_576 else { throw Unreadable() }
        return try JSONDecoder().decode(type, from: Data(contentsOf: file))
    }

    private static func split(in restoreDirectory: URL) throws -> String? {
        var held: [Int: Int] = [:]
        var written: Set<Int> = []
        for place in places {
            guard let saved = try read(Saved.self, at: savedSessions(in: restoreDirectory, place: place)) else { continue }
            guard saved.version == 1 else { throw Unreadable() }
            written.insert(place)
            if !saved.sessions.isEmpty { held[place] = saved.sessions.count }
        }
        let owners = try read(Owners.self, at: restoreDirectory.appendingPathComponent("owners.json"))
        if let owners {
            guard owners.version == 1 else { throw Unreadable() }
            guard owners.moves.isEmpty else { return "A terminal is moving between servers. Try again shortly." }
        }
        // Sessions an owner saved before it died are split in the same way, so nobody need be running.
        if held.count <= 1 {
            // An older release looks in the first place only. A numbered owner takes that over
            // shortly after the last terminal elsewhere has gone.
            return held.keys.allSatisfy { $0 == 0 } ? nil
                : "The previous server is still finishing up. Try again shortly."
        }
        var previous: Int?
        if let current = owners?.owners.first?.number {
            let place = written.contains(current) ? current : 0
            previous = held.filter { $0.key != place }.values.reduce(0, +)
        }
        switch previous {
        case 1?:
            return "1 terminal is still on the previous server. It moves by itself when it finishes, "
                + "or you can close it. Then switch back."
        case let count? where count > 1:
            return "\(count) terminals are still on the previous server. They move by themselves when "
                + "they finish, or you can close them. Then switch back."
        default:
            return "Some terminals are still on the previous server. They move by themselves when "
                + "they finish, or you can close them. Then switch back."
        }
    }
}
