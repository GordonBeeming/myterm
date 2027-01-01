import Compression
import CryptoKit
import Foundation

/// The account's layout key. `generation` rises each time a device is removed.
public struct AccountLayoutKey: Equatable, Sendable {
    public static let keyBytes = 32
    public let generation: UInt32
    public let key: Data

    public init(generation: UInt32, key: Data) throws {
        guard key.count == Self.keyBytes else { throw AccountError.invalidLayoutKey }
        self.generation = generation
        self.key = key
    }
}

extension AccountLayoutKey: Codable {
    private enum Keys: String, CodingKey { case generation, key }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        let encoded = try values.decode(String.self, forKey: .key)
        guard let key = Data(base64URL: encoded) else { throw AccountError.invalidLayoutKey }
        try self.init(generation: values.decode(UInt32.self, forKey: .generation), key: key)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: Keys.self)
        try values.encode(generation, forKey: .generation)
        try values.encode(key.base64URL, forKey: .key)
    }
}

/// `1 ‖ generation (u32 BE) ‖ revision (u64 BE) ‖ AES-GCM(zlib(JSON))`. The header and the
/// account's anchor are authenticated, so a copy carries the revision it was written as.
public enum AccountLayoutSeal {
    /// What the relay's account state holds.
    public static let maximumSealedBytes = 48 * 1_024 - 128
    private static let version: UInt8 = 1
    private static let headerBytes = 13
    private static let boxOverheadBytes = 12 + 16
    /// Far above any real layout; stops a hostile member expanding a few kilobytes without end.
    private static let maximumPlainBytes = 8 * 1_024 * 1_024

    public struct Header: Equatable, Sendable {
        public let generation: UInt32
        /// The relay revision this copy was written to become.
        public let revision: Int64
    }

    public static func seal(_ layout: AccountLayout, key: AccountLayoutKey, anchor: String,
                            revision: Int64) throws -> Data {
        guard !layout.isReadOnly else { throw AccountError.layoutReadOnly }
        let compressed = try compress(layout)
        let size = headerBytes + boxOverheadBytes + compressed.count
        guard size <= maximumSealedBytes else {
            throw AccountError.layoutTooLarge(bytes: size, limit: maximumSealedBytes)
        }
        guard revision > 0 else { throw AccountError.layoutUndecryptable }
        var generation = key.generation.bigEndian
        var written = UInt64(revision).bigEndian
        let header = Data([version]) + withUnsafeBytes(of: &generation) { Data($0) }
            + withUnsafeBytes(of: &written) { Data($0) }
        let box = try AES.GCM.seal(compressed, using: SymmetricKey(data: key.key),
                                   authenticating: context(anchor, header: header))
        guard let combined = box.combined else { throw AccountError.invalidLayoutKey }
        return header + combined
    }

    public static func open(_ sealed: Data, key: AccountLayoutKey, anchor: String) throws -> AccountLayout {
        let generation = try header(of: sealed).generation
        guard generation == key.generation else { throw AccountError.layoutKeyNeeded(generation: generation) }
        let plain: Data
        do {
            let box = try AES.GCM.SealedBox(combined: Data(sealed.dropFirst(headerBytes)))
            plain = try AES.GCM.open(box, using: SymmetricKey(data: key.key), authenticating: context(anchor, header: Data(sealed.prefix(headerBytes))))
        } catch {
            throw AccountError.layoutUndecryptable
        }
        let json = try inflate(plain)
        do {
            return try JSONDecoder().decode(AccountLayout.self, from: json)
        } catch {
            // A newer version may have changed a shape this one cannot read at all.
            if let probe = try? JSONDecoder().decode(VersionProbe.self, from: json),
               probe.version > AccountLayout.currentVersion {
                throw AccountError.layoutReadOnly
            }
            throw AccountError.layoutUndecryptable
        }
    }

    /// What a sealed copy says about itself. Only `open` proves it.
    public static func header(of sealed: Data) throws -> Header {
        guard let first = sealed.first else { throw AccountError.layoutUndecryptable }
        guard first == version else { throw AccountError.layoutReadOnly }
        guard sealed.count > headerBytes + boxOverheadBytes else { throw AccountError.layoutUndecryptable }
        let generation = sealed.dropFirst().prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let revision = sealed.dropFirst(5).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard let revision = Int64(exactly: revision) else { throw AccountError.layoutUndecryptable }
        return Header(generation: generation, revision: revision)
    }

    /// Throws `layoutTooLarge` for a layout the account could not hold, without needing the key.
    static func checkSize(_ layout: AccountLayout) throws {
        let size = headerBytes + boxOverheadBytes + (try compress(layout)).count
        guard size <= maximumSealedBytes else {
            throw AccountError.layoutTooLarge(bytes: size, limit: maximumSealedBytes)
        }
    }

    private struct VersionProbe: Decodable { let version: Int }

    private static func context(_ anchor: String, header: Data) -> Data {
        Data(("myterm-layout-v1" + anchor).utf8) + header
    }

    static func encode(_ layout: AccountLayout) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(layout)
    }

    private static func compress(_ layout: AccountLayout) throws -> Data {
        try zlib(try encode(layout))
    }

    /// RFC 1950. Foundation's `.zlib` is the bare deflate stream, so the wrapper is added here for
    /// clients that are not built on Foundation.
    static func zlib(_ plain: Data) throws -> Data {
        let deflated = try (plain as NSData).compressed(using: .zlib) as Data
        var checksum = adler32(plain).bigEndian
        return Data([0x78, 0x9c]) + deflated + withUnsafeBytes(of: &checksum) { Data($0) }
    }

    static func inflate(_ wrapped: Data) throws -> Data {
        guard wrapped.count > 6, wrapped.first == 0x78 else { throw AccountError.layoutUndecryptable }
        var output = Data()
        do {
            let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
                guard let chunk else { return }
                guard output.count + chunk.count <= maximumPlainBytes else {
                    throw AccountError.layoutUndecryptable
                }
                output.append(chunk)
            }
            try filter.write(Data(wrapped.dropFirst(2).dropLast(4)))
            try filter.finalize()
        } catch {
            throw AccountError.layoutUndecryptable
        }
        let expected = wrapped.suffix(4).reduce(0) { ($0 << 8) | UInt32($1) }
        guard adler32(output) == expected else { throw AccountError.layoutUndecryptable }
        return output
    }

    private static func adler32(_ data: Data) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in data {
            a = (a + UInt32(byte)) % 65_521
            b = (b + a) % 65_521
        }
        return b << 16 | a
    }
}
