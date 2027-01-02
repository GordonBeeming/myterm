import CryptoKit
import Foundation
import MyTermCore
import MyTermRemote

typealias Cookie = RemoteBrowserCookie
typealias Jar = [String: Cookie]

enum SharingFailure: Error {
    case invalidSnapshot, stale, changed, disabled, tooLarge, busy
}

extension RemoteBrowserCookie {
    func fingerprint() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return Data(SHA256.hash(data: try encoder.encode(self)))
    }

    func replacingDomain(_ host: String) throws -> Self {
        try Self(name: name, value: value, domain: host, path: path, expiresAt: expiresAt,
                 isSecure: isSecure, isHTTPOnly: isHTTPOnly, sameSite: sameSite)
    }

    /// A proxy alias belongs to exactly one profile. Never import another profile's
    /// alias as a public hostname or translate a parent domain into a host cookie.
    func canonical(profile: UUID, virtual: Bool) throws -> Self? {
        let prefix = domain.hasPrefix(".") ? "." : ""
        let host = String(domain.dropFirst(prefix.count))
        guard RemoteLoopback.isVirtual(host) else { return self }
        guard virtual, let real = RemoteLoopback.realHost(host),
              RemoteLoopback.needsVirtualName(real),
              RemoteLoopback.virtualHost(for: real, scope: profile) == host else { return nil }
        return try replacingDomain(prefix + real)
    }

    func localized(profile: UUID, virtual: Bool) throws -> Self {
        let prefix = domain.hasPrefix(".") ? "." : ""
        let host = String(domain.dropFirst(prefix.count))
        guard !RemoteLoopback.isVirtual(host) else { throw SharingFailure.invalidSnapshot }
        guard virtual, RemoteLoopback.needsVirtualName(host) else { return self }
        return try replacingDomain(prefix + RemoteLoopback.virtualHost(for: host, scope: profile))
    }
}

struct CookieBaseline: Codable, Equatable {
    struct Entry: Codable, Equatable {
        let fingerprint: Data
        let expiry: Date?
        let remoteFingerprint: Data
    }
    var seed: UUID?
    var revision: UInt64 = 0
    var published: UInt64 = 0
    var applied: [String: Entry] = [:]
    var pendingDeletes: Set<String> = []
    var acknowledgedDeletes: [String: UInt64] = [:]

    mutating func observe(_ jar: Jar, now: Date) {
        for (id, entry) in applied where jar[id] == nil && (entry.expiry.map { $0 > now } ?? true) {
            pendingDeletes.insert(id)
        }
        pendingDeletes.subtract(jar.keys)
    }

    /// A write can succeed while a redirect changes or removes the new cookie.
    /// Remember only values known to be on both sides, so the next read sees
    /// those changes as edits instead of treating this as a first join.
    mutating func recordSharedValues(local: Jar, snapshot: CookieSnapshot, revision: UInt64) throws {
        published = revision
        // A sign-out that made it to the mailbox is complete even if applying
        // unrelated remote edits is interrupted. A later login is a new edit.
        for id in pendingDeletes where local[id] == nil && snapshot.cookies[id] == nil {
            pendingDeletes.remove(id)
            applied[id] = nil
            acknowledgedDeletes[id] = revision
        }
        for (id, cookie) in local where snapshot.cookies[id] == cookie {
            let fingerprint = try cookie.fingerprint()
            applied[id] = Entry(fingerprint: fingerprint, expiry: cookie.expiresAt, remoteFingerprint: fingerprint)
        }
    }

    mutating func observeDuringHydration(original: Jar, latest: Jar, snapshot: CookieSnapshot,
                                          ignored: Set<String>) throws {
        for (id, remote) in snapshot.cookies where !ignored.contains(id) && original[id] != latest[id] {
            if let changed = latest[id] {
                pendingDeletes.remove(id)
                if changed != remote { try rememberImport(id: id, snapshot: snapshot) }
            } else if original[id] != nil {
                pendingDeletes.insert(id)
            }
        }
    }

    mutating func rememberImport(id: String, snapshot: CookieSnapshot) throws {
        guard let cookie = snapshot.cookies[id] else { throw SharingFailure.invalidSnapshot }
        let fingerprint = try cookie.fingerprint()
        applied[id] = Entry(fingerprint: fingerprint, expiry: cookie.expiresAt, remoteFingerprint: fingerprint)
    }

    mutating func afterApplying(_ snapshot: CookieSnapshot, actual: Jar, ignored: Set<String>,
                                revision: UInt64) throws {
        let previous = applied
        let accepted = actual.filter { snapshot.cookies[$0.key]?.value == $0.value.value }
        try acknowledge(accepted, revision: revision, remote: snapshot.cookies)
        for id in snapshot.cookies.keys where accepted[id] == nil && !ignored.contains(id) {
            guard let known = previous[id] else { continue }
            applied[id] = known
            if actual[id] == nil { pendingDeletes.insert(id) }
        }
    }

    mutating func acknowledge(_ jar: Jar, revision: UInt64, remote: Jar? = nil) throws {
        self.revision = revision
        published = revision
        applied.removeAll(keepingCapacity: true)
        for (id, cookie) in jar {
            applied[id] = try Entry(fingerprint: cookie.fingerprint(), expiry: cookie.expiresAt,
                                    remoteFingerprint: (remote?[id] ?? cookie).fingerprint())
        }
        pendingDeletes.removeAll()
        acknowledgedDeletes.removeAll()
    }
}

struct CookieSnapshot: Codable, Equatable {
    var seed: UUID?
    var cookies: Jar = [:]
    var deletions: [String: UInt64] = [:]

    func validate(revision: UInt64) throws {
        guard cookies.count + deletions.count <= 8192,
              deletions.values.allSatisfy({ $0 > 0 && $0 <= revision }) else {
            throw SharingFailure.invalidSnapshot
        }
        for (id, cookie) in cookies {
            try cookie.validate()
            guard id == cookie.sortKey, deletions[id] == nil,
                  ![cookie.name, cookie.domain, cookie.path].contains(where: { $0.contains("\u{1f}") }),
                  !RemoteLoopback.isVirtual(cookie.domain) else {
                throw SharingFailure.invalidSnapshot
            }
        }
    }

    /// A first read after process launch is never evidence of sign-out. WebKit may
    /// have discarded the entire session jar. Only an observed deletion travels.
    func merging(local: Jar, baseline: CookieBaseline, revision: UInt64, now: Date) throws -> Self {
        guard revision >= baseline.revision, revision < UInt64.max else { throw SharingFailure.stale }
        var result = self
        // Offline clients have no age limit. Only a subsequent acknowledged
        // login may supersede a deletion, never an unrelated revision.
        for (id, cookie) in cookies where cookie.hasExpired(asOf: now) {
            result.cookies[id] = nil
        }
        for id in baseline.pendingDeletes where local[id] == nil && result.cookies[id] != nil {
            result.cookies[id] = nil
            result.deletions[id] = revision + 1
        }
        for (id, cookie) in local where !cookie.hasExpired(asOf: now) {
            let prior = baseline.applied[id]
            if let prior, try prior.fingerprint == cookie.fingerprint() { continue }
            // A first join cannot overwrite a sign-in it has never observed.
            if prior == nil, result.cookies[id] != nil { continue }
            if let deletion = result.deletions[id],
               deletion > max(baseline.revision, baseline.acknowledgedDeletes[id] ?? 0) { continue }
            if let prior, result.cookies[id] == nil, revision > baseline.revision,
               !(prior.expiry.map { $0 <= now } ?? false),
               cookies[id]?.hasExpired(asOf: now) != true { continue }
            result.cookies[id] = cookie
            result.deletions[id] = nil
        }
        return result
    }
}
