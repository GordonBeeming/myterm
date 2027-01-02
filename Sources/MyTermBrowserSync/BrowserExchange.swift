import Foundation
import MyTermCore
import MyTermRemote

protocol BrowserChannel: BrowserMailbox {
    func browserReset(key: String, expected: UInt64, data: Data, generation: UInt32) async throws -> Bool
    func browserLayoutKey() async throws -> AccountLayoutKey
    func layoutKey(generation: UInt32?) async throws -> AccountLayoutKey?
}

extension AccountServerClient: BrowserChannel {}

struct BrowserExchange {
    let channel: any BrowserChannel
    let group: BrowserGroup
    let profile: UUID
    let generation: UInt32

    @MainActor
    func reconcile(local: Jar, baseline: CookieBaseline, now: Date,
                   check: () throws -> Void) async throws -> (CookieSnapshot, UInt64) {
        let key = group.key(profile: profile)
        for _ in 0..<4 {
            try check()
            let record = try await channel.browserRead(key: key, generation: generation)
            if record.revision == 0 {
                if baseline.revision > 0 || baseline.published > 0 { throw RecoveryReason.missing }
                guard group.createdHere else { throw RecoveryReason.unseeded }
            }
            guard record.revision < UInt64.max,
                  record.generation <= generation else { throw SharingFailure.stale }
            let snapshot: CookieSnapshot
            if record.revision == 0 {
                guard record.data.isEmpty else { throw SharingFailure.invalidSnapshot }
                snapshot = CookieSnapshot()
            } else {
                let bytes: Data
                if record.generation == generation {
                    bytes = try group.open(record.data, profile: profile, revision: record.revision)
                } else {
                    guard let old = try await channel.layoutKey(generation: record.generation),
                          old.generation == record.generation else { throw RecoveryReason.missingKey(record.revision) }
                    bytes = try group.openPrevious(record.data, profile: profile, revision: record.revision, layoutKey: old)
                }
                snapshot = try JSONDecoder().decode(CookieSnapshot.self, from: bytes)
                try snapshot.validate(revision: record.revision)
            }
            if let seed = snapshot.seed {
                guard seed == baseline.seed else { throw RecoveryReason.interrupted(record.revision) }
                let fresh = CookieSnapshot(cookies: local)
                let sealed = try group.seal(JSONEncoder().encode(fresh), profile: profile, revision: record.revision + 1)
                try check()
                if try await channel.browserWrite(key: key, expected: record.revision, data: sealed,
                                                  transient: false, generation: generation) {
                    return (fresh, record.revision + 1)
                }
                continue
            }
            if record.revision < max(baseline.revision, baseline.published) {
                // A server may have lost storage or rolled back. Never silently
                // replace this client's newer acknowledged state.
                throw RecoveryReason.replaced(record.revision)
            }
            // Rotate the authoritative state before merging. An offline client may
            // still have cookies deleted by someone else before the rotation.
            let rotating = record.generation != generation
            let merged = rotating ? snapshot : try snapshot.merging(
                local: local, baseline: baseline, revision: record.revision, now: now)
            try check()
            if record.revision > 0 && !rotating && merged == snapshot { return (merged, record.revision) }
            let revision = record.revision + 1
            try merged.validate(revision: revision)
            let sealed = try group.seal(JSONEncoder().encode(merged), profile: profile, revision: revision)
            guard sealed.count <= 512 * 1024 else { throw SharingFailure.tooLarge }
            try check()
            let wrote = try await channel.browserWrite(key: key, expected: record.revision, data: sealed,
                                                       transient: false, generation: generation)
            if wrote && !rotating { return (merged, revision) }
        }
        throw SharingFailure.busy
    }
}


enum RecoveryReason: Error, Equatable {
    case expired(UInt64)
    case missingKey(UInt64)
    case interrupted(UInt64)
    case replaced(UInt64)
    case unseeded
    case missing
}
