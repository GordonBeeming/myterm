import CryptoKit
import Foundation
import MyTermCore
import WebKit

/// Keeps one persistent website data store per browser profile, so the native-proxy browser holds
/// its cookies across reconnects and tab changes instead of starting over each time.
///
/// Only one live web view may use a given store: `proxyConfigurations` is a property of the data
/// store, not of the web view, so a second view pointing the same store at its own loopback proxy
/// would silently retarget the first one's traffic and break its artifact origin.
///
/// Process-wide rather than per scene, because the thing it guards is process-wide: WebKit gives one
/// data store per identifier for the whole app. The companion supports multiple scenes, so a
/// per-scene cache let two iPad windows hold the same store without either knowing.
@MainActor
final class BrowserProfileStores {
    static let shared = BrowserProfileStores()

    private static let ownershipKey = "browserProfileStoreOwners"
    /// Written by earlier versions that copied cookies from a Mac.
    private static let baselineKey = "browserProfileCookieBaselines"

    private struct Holder {
        let owner: UUID
        /// Stands the holder down. Awaited before the store changes hands.
        let standDown: () async -> Void
    }

    private var stores: [UUID: WKWebsiteDataStore] = [:]
    private var holders: [UUID: Holder] = [:]
    private var removals: [UUID: Task<Void, Never>] = [:]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The store identifier for a tab's browser profile, or for its workspace when it names none.
    /// Derived per server, so two servers never share sign-ins.
    nonisolated static func identifier(hostID: UUID, profileStoreID: UUID?, workspaceID: UUID) -> UUID {
        let key = profileStoreID.map { "profile|\($0.uuidString)" } ?? "workspace|\(workspaceID.uuidString)"
        return derivedUUID(from: "myterm-companion|browser-data-profile|\(hostID.uuidString)|\(key)")
    }

    /// Hands the store to `owner`, a token identifying one live web view rather than its route: the
    /// same tab can be open in two scenes, so a route cannot tell two holders apart.
    ///
    /// Any current holder is asked to stand down first.
    func acquire(
        identifier: UUID,
        owner: UUID,
        hostID: UUID,
        standDown: @escaping () async -> Void
    ) async -> WKWebsiteDataStore {
        while true {
            if let removal = removals[identifier] {
                await removal.value
                continue
            }
            guard let previous = holders[identifier], previous.owner != owner else { break }
            holders.removeValue(forKey: identifier)
            await previous.standDown()
        }

        let store = stores[identifier] ?? WKWebsiteDataStore(forIdentifier: identifier)
        stores[identifier] = store
        recordOwnership(identifier: identifier, hostID: hostID)
        holders[identifier] = Holder(owner: owner, standDown: standDown)
        return store
    }

    func release(identifier: UUID, owner: UUID) {
        guard holders[identifier]?.owner == owner else { return }
        holders.removeValue(forKey: identifier)
        stores[identifier]?.proxyConfigurations = []
    }

    func store(identifier: UUID) -> WKWebsiteDataStore? { stores[identifier] }

    /// Forgets a server's jars, so signing out leaves no sign-ins on the phone. The
    /// identifier-to-server map is stored rather than kept in memory because
    /// an account is often left in a launch where no browser tab was ever opened, and an in-memory
    /// map would be empty exactly then. The identifiers are derived hashes, not secrets.
    func removeStores(hostID: UUID) async {
        let identifiers = ownership.compactMap { key, value -> UUID? in
            // Owned profile IDs are derived UUIDv5 values. WebKit throws an Objective-C
            // exception for an invalid identifier, so keep corrupt defaults out of its API.
            guard value == hostID.uuidString, let identifier = UUID(uuidString: key),
                  identifier.uuid.6 & 0xf0 == 0x50 else { return nil }
            return identifier
        }
        for identifier in identifiers {
            if let removal = removals[identifier] {
                await removal.value
                continue
            }
            let removal = Task { @MainActor in
                defer { removals.removeValue(forKey: identifier) }
                await clearStore(identifier: identifier, hostID: hostID)
            }
            removals[identifier] = removal
            await removal.value
        }
    }

    private func clearStore(identifier: UUID, hostID: UUID) async {
        guard ownership[identifier.uuidString] == hostID.uuidString else { return }
        if let holder = holders.removeValue(forKey: identifier) {
            await holder.standDown()
        }
        // The static deletion API can crash inside WebKit when called before a web view has
        // initialized it on iOS 27. Clear the site's data through its store instead.
        let store = stores[identifier] ?? WKWebsiteDataStore(forIdentifier: identifier)
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        stores.removeValue(forKey: identifier)
        defaults.removeObject(forKey: Self.baselineKey)
        var owners = ownership
        owners.removeValue(forKey: identifier.uuidString)
        defaults.set(owners, forKey: Self.ownershipKey)
    }

    /// Clears browser data left by interrupted removal after the saved host catalog is loaded.
    func removeStoresForUnknownHosts(keeping hostIDs: Set<UUID>) async {
        let known = Set(hostIDs.map(\.uuidString))
        let orphans = Set(ownership.values).subtracting(known)
        for orphan in orphans {
            guard let hostID = UUID(uuidString: orphan) else { continue }
            await removeStores(hostID: hostID)
        }
    }

    private var ownership: [String: String] {
        defaults.dictionary(forKey: Self.ownershipKey) as? [String: String] ?? [:]
    }

    private func recordOwnership(identifier: UUID, hostID: UUID) {
        var owners = ownership
        guard owners[identifier.uuidString] != hostID.uuidString else { return }
        owners[identifier.uuidString] = hostID.uuidString
        defaults.set(owners, forKey: Self.ownershipKey)
    }

    /// The same shape as the Mac's `BrowserDataProfileResolver`: a
    /// SHA-256 digest trimmed to 16 bytes with the version and variant bits set for a v5 UUID.
    nonisolated private static func derivedUUID(from namespace: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data(namespace.utf8)))
        let bytes = digest.prefix(16).enumerated().map { index, byte -> UInt8 in
            switch index {
            case 6: return (byte & 0x0F) | 0x50
            case 8: return (byte & 0x3F) | 0x80
            default: return byte
            }
        }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
