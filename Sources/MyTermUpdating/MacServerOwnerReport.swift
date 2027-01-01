import Foundation

/// What each running session owner of an instance is, because after an update the selected version
/// says nothing about the terminals an earlier server still holds.
public struct MacServerOwnerReport: Equatable {
    public struct Owner: Codable, Equatable, Sendable {
        public let pid: pid_t
        /// Nil for a server outside a bundle, which does not say.
        public let version: String?
        /// Nil when its saved terminals could not be read, never a guess of none.
        public let sessions: Int?
    }

    let owners: [Owner]
    /// Terminals not yet on the selected version. Nil when that can't be told.
    let sessionsOnEarlierVersions: Int?

    private struct Ledger: Decodable {
        struct Slot: Decodable {
            struct Seen: Decodable { let pid: pid_t }
            let number: Int
            let process: Seen
        }
        /// The first is the one new terminals go to.
        let owners: [Slot]
    }

    private struct Saved: Decodable {
        struct Session: Decodable {}
        let sessions: [Session]
    }

    init(restoreDirectory: URL, running: [pid_t], selectedVersion: String,
         executable: (pid_t) throws -> URL) {
        let ledger: Ledger? = (try? Data(contentsOf: restoreDirectory.appendingPathComponent("owners.json")))
            .flatMap { try? JSONDecoder().decode(Ledger.self, from: $0) }
        // Without the record there is one owner and it saves in the first place.
        func place(_ pid: pid_t) -> Int? {
            if let number = ledger?.owners.first(where: { $0.process.pid == pid })?.number { return number }
            return ledger == nil && running.count == 1 ? 0 : nil
        }
        /// Nil for a file that is not there; throws for one that can't be read.
        func count(_ place: Int) throws -> Int? {
            let file = ServerSwitchBack.savedSessions(in: restoreDirectory, place: place)
            do {
                return try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file)).sessions.count
            } catch CocoaError.fileReadNoSuchFile {
                return nil
            }
        }
        func sessions(_ pid: pid_t) -> Int? {
            guard let place = place(pid) else { return nil }
            do {
                if let found = try count(place) { return found }
                // A numbered owner that took over the first place saves there.
                return place == 0 ? 0 : try count(0) ?? 0
            } catch {
                return nil
            }
        }
        let owners = running.map { pid in
            Owner(pid: pid, version: (try? executable(pid)).flatMap(Self.version), sessions: sessions(pid))
        }
        self.owners = owners
        let current = ledger?.owners.first?.process.pid
        var total: Int? = 0
        for owner in owners {
            if owner.version == selectedVersion { continue }
            // One that does not say its version is an earlier one when new terminals go elsewhere.
            // Otherwise it can't be told which it is.
            let isKnownEarlier = owner.version != nil || (running.count > 1 && owner.pid != current)
            if owner.sessions == 0 { continue }
            guard isKnownEarlier, let sessions = owner.sessions, let sum = total else {
                total = nil
                continue
            }
            total = sum + sessions
        }
        sessionsOnEarlierVersions = total
    }

    /// Read from the server's own bundle, or the one beside a standalone copy of it.
    private static func version(of server: URL) -> String? {
        let bundled = MacServerProvenance.isBundledServer(server) ? server
            : MacServerProvenance.serverInBundle(payload: server.deletingLastPathComponent())
        let info = bundled.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: info),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return values["CFBundleShortVersionString"] as? String
    }
}
