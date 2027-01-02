import CryptoKit
import Foundation
import MyTermRemote

/// The jar can be much larger than a Keychain item. Only a device-local key
/// goes in Keychain. The sealed file contains fingerprints and deletion intent.
struct BrowserBaselineStore {
    let secrets: any SecretStore
    let directory: URL
    let account: String

    private var name: String {
        SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func load() throws -> CookieBaseline {
        let file = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return CookieBaseline() }
        guard let key = try secrets.read(account: account) else { throw SharingFailure.stale }
        let data = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: file)),
                                    using: SymmetricKey(data: key), authenticating: Data(account.utf8))
        return try JSONDecoder().decode(CookieBaseline.self, from: data)
    }

    func save(_ baseline: CookieBaseline) throws {
        let key: SymmetricKey
        if let data = try secrets.read(account: account) {
            key = SymmetricKey(data: data)
        } else {
            key = SymmetricKey(size: .bits256)
            try secrets.write(key.withUnsafeBytes { Data($0) }, account: account)
        }
        let bytes = try JSONEncoder().encode(baseline)
        guard let sealed = try AES.GCM.seal(bytes, using: key, authenticating: Data(account.utf8)).combined else {
            throw SharingFailure.invalidSnapshot
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try sealed.write(to: directory.appendingPathComponent(name), options: .atomic)
    }
}
