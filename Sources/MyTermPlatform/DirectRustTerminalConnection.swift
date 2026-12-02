#if DEBUG || MYTERM_RUST_WORKSPACES
import CryptoKit
import Darwin
import Foundation
import MyTermRemote
import Network
import Security
import os

struct DirectRustTerminalEndpoint: Sendable {
    private struct Configuration: Decodable {
        let host: String
        let port: UInt16
        let serverCertificateSHA256: String
        let clientCredentialFile: String
    }

    private let host: NWEndpoint.Host
    private let port: NWEndpoint.Port
    private let pin: Data
    private let credentialFile: String

    let selectionFileName: String

    static func configured(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Self? {
        guard let path = environment["MYTERM_RUST_DIRECT_CONFIG"] else { return nil }
        guard path.hasPrefix("/") else {
            throw LocalRustTerminalError.directConfiguration("Set MYTERM_RUST_DIRECT_CONFIG to an absolute JSON file path.")
        }
        guard let bytes = readOwnedFile(at: path, limit: 16 * 1_024, forbiddenPermissions: 0o022) else {
            throw LocalRustTerminalError.directConfiguration("Use a regular direct endpoint JSON file owned by this user and writable only by its owner.")
        }
        do {
            return try Self(JSONDecoder().decode(Configuration.self, from: bytes))
        } catch let error as LocalRustTerminalError {
            throw error
        } catch {
            throw LocalRustTerminalError.directConfiguration("The direct endpoint JSON could not be read.")
        }
    }

    private init(_ configuration: Configuration) throws {
        let digest = configuration.serverCertificateSHA256.lowercased()
        let characters = Array(digest.utf8)
        guard !configuration.host.isEmpty,
              configuration.host.utf8.count <= 253,
              !configuration.host.contains(where: { $0.isWhitespace || $0.isNewline }),
              configuration.port != 0,
              let port = NWEndpoint.Port(rawValue: configuration.port),
              characters.count == 64,
              characters.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              configuration.clientCredentialFile.hasPrefix("/") else {
            throw LocalRustTerminalError.directConfiguration("Provide a host, port, SHA-256 certificate fingerprint and absolute credential file path.")
        }
        pin = Data(stride(from: 0, to: characters.count, by: 2).map {
            let high = characters[$0]
            let low = characters[$0 + 1]
            return (high < 58 ? high - 48 : high - 87) * 16 + (low < 58 ? low - 48 : low - 87)
        })
        host = NWEndpoint.Host(configuration.host)
        self.port = port
        credentialFile = configuration.clientCredentialFile
        selectionFileName = "rust-terminal-direct-\(digest).json"
    }

    func connect() async throws -> LocalRustTerminalConnection {
        let transport = DirectRustTerminalStream(host: host, port: port, pin: pin)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let credential = try readCredential()
                        try transport.start()
                        try transport.authenticate(with: credential)
                        transport.startHeartbeat()
                        continuation.resume(returning: LocalRustTerminalConnection(direct: transport))
                    } catch {
                        transport.disconnect()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            transport.disconnect()
        }
    }

    private func readCredential() throws -> Data {
        guard let bytes = Self.readOwnedFile(at: credentialFile, limit: 32, forbiddenPermissions: 0o077),
              bytes.count == 32 else {
            throw LocalRustTerminalError.directConfiguration(
                "The direct client credential must be a private 32-byte regular file owned by this user."
            )
        }
        return bytes
    }

    private static func readOwnedFile(at path: String, limit: Int, forbiddenPermissions: mode_t) -> Data? {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == geteuid(),
              metadata.st_mode & forbiddenPermissions == 0,
              (1 ... Int64(limit)).contains(metadata.st_size),
              let bytes = try? file.read(upToCount: limit + 1),
              (1 ... limit).contains(bytes.count) else { return nil }
        return bytes
    }
}

final class DirectRustTerminalStream: Sendable {
    private static let applicationProtocol = "myterm-direct-terminal/1"
    private static let timeout = DispatchTimeInterval.seconds(5)
    private static let maximumRecord = NativeTerminalWire.maximumRecord
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let heartbeat: any DispatchSourceTimer & Sendable
    private let heartbeatPending = OSAllocatedUnfairLock(initialState: false)
    private let rejectedPeer: OSAllocatedUnfairLock<Bool>
    // Only the connection's serial reads queue accesses record framing.
    private let recordRemaining = OSAllocatedUnfairLock(initialState: 0)

    init(host: NWEndpoint.Host, port: NWEndpoint.Port, pin: Data) {
        let queue = DispatchQueue(label: "myterm.rust-terminal.direct")
        self.queue = queue
        heartbeat = DispatchSource.makeTimerSource(queue: queue)
        let rejectedPeer = OSAllocatedUnfairLock(initialState: false)
        self.rejectedPeer = rejectedPeer
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_add_tls_application_protocol(options, Self.applicationProtocol)
        sec_protocol_options_set_verify_block(options, { metadata, _, complete in
            var expected = false
            var receivedLeaf = false
            let chainAvailable = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
                guard !receivedLeaf else { return }
                receivedLeaf = true
                let leaf = sec_certificate_copy_ref(certificate).takeRetainedValue()
                let der = SecCertificateCopyData(leaf) as Data
                expected = Data(SHA256.hash(data: der)) == pin
            }
            let verified = chainAvailable && expected
            rejectedPeer.withLock { $0 = !verified }
            complete(verified)
        }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.preferNoProxies = true
        connection = NWConnection(host: host, port: port, using: parameters)
        heartbeat.setEventHandler { [weak self] in self?.sendHeartbeat() }
        heartbeat.schedule(deadline: .distantFuture)
        heartbeat.activate()
    }

    deinit { disconnect() }

    func start() throws {
        let ready = DirectIOResult<Void>()
        connection.stateUpdateHandler = { [connection, rejectedPeer] state in
            switch state {
            case .ready:
                guard let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                      let negotiated = sec_protocol_metadata_get_negotiated_protocol(metadata.securityProtocolMetadata),
                      String(cString: negotiated) == Self.applicationProtocol else {
                    ready.resolve(.failure(LocalRustTerminalError.directPeer))
                    return
                }
                ready.resolve(.success(()))
            case .waiting:
                if rejectedPeer.withLock({ $0 }) {
                    ready.resolve(.failure(LocalRustTerminalError.directPeer))
                }
            case .failed:
                ready.resolve(.failure(rejectedPeer.withLock { $0 }
                    ? LocalRustTerminalError.directPeer : LocalRustTerminalError.directUnavailable))
            case .cancelled:
                ready.resolve(.failure(LocalRustTerminalError.directUnavailable))
            default:
                break
            }
        }
        connection.start(queue: queue)
        defer { connection.stateUpdateHandler = nil }
        do {
            try completed(ready, cancelOnTimeout: false)
        } catch LocalRustTerminalError.directTimeout {
            if rejectedPeer.withLock({ $0 }) {
                throw LocalRustTerminalError.directPeer
            }
            if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
                throw LocalRustTerminalError.directLocalNetwork
            }
            throw LocalRustTerminalError.directUnavailable
        }
    }

    func authenticate(with credential: Data) throws {
        try send(credential, bounded: true)
        do {
            guard try receive(exactly: 1) == Data([1]) else {
                throw LocalRustTerminalError.directAdmission
            }
        } catch LocalRustTerminalError.directDisconnected {
            throw LocalRustTerminalError.directAdmission
        }
    }

    func startHeartbeat() {
        heartbeat.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(50))
    }

    private func sendHeartbeat() {
        let canSend = heartbeatPending.withLock { pending in
            guard !pending else { return false }
            pending = true
            return true
        }
        guard canSend else { return }
        connection.send(content: Data([0, 0]), isComplete: false, completion: .contentProcessed { [weak self] error in
            self?.heartbeatPending.withLock { $0 = false }
            if error != nil { self?.disconnect() }
        })
    }

    func disconnect() {
        heartbeat.cancel()
        connection.cancel()
    }

    func write(_ bytes: Data) throws {
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let count = min(Self.maximumRecord, bytes.endIndex - offset)
            var length = UInt16(count).bigEndian
            var record = withUnsafeBytes(of: &length) { Data($0) }
            record.append(bytes[offset ..< offset + count])
            try send(record)
            offset += count
        }
    }

    private func send(_ bytes: Data, bounded: Bool = false) throws {
        let sent = DirectIOResult<Void>()
        connection.send(content: bytes, isComplete: false, completion: .contentProcessed { error in
            sent.resolve(error == nil ? .success(()) : .failure(LocalRustTerminalError.directDisconnected))
        })
        // Terminal input can wait behind a busy PTY. A separate receive
        // deadline cancels the connection if the peer stops sending health.
        try completed(sent, bounded: bounded)
    }

    func read(exactly count: Int) throws -> Data {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            var remaining = recordRemaining.withLock { $0 }
            if remaining == 0 {
                let header = try receive(exactly: 2)
                do { remaining = try NativeTerminalWire.recordLength(header) }
                catch { throw LocalRustTerminalError.invalidMessage }
                if remaining == 0 { continue }
            }
            let needed = min(count - data.count, remaining)
            data.append(try receive(exactly: needed))
            let unread = remaining - needed
            recordRemaining.withLock { $0 = unread }
        }
        return data
    }

    private func receive(exactly count: Int) throws -> Data {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            let received = DirectIOResult<Data>()
            connection.receive(minimumIncompleteLength: 1, maximumLength: count - data.count) { bytes, _, _, error in
                if error == nil, let bytes, !bytes.isEmpty {
                    received.resolve(.success(bytes))
                } else {
                    received.resolve(.failure(LocalRustTerminalError.directDisconnected))
                }
            }
            data.append(try completed(received))
        }
        return data
    }

    private func completed<Value>(_ result: DirectIOResult<Value>, bounded: Bool = true, cancelOnTimeout: Bool = true) throws -> Value {
        let deadline: DispatchTime = bounded ? .now() + Self.timeout : .distantFuture
        guard let completion = result.wait(until: deadline) else {
            if cancelOnTimeout { disconnect() }
            throw LocalRustTerminalError.directTimeout
        }
        return try completion.get()
    }
}

private final class DirectIOResult<Value: Sendable>: Sendable {
    private let result = OSAllocatedUnfairLock(initialState: Result<Value, any Error>?.none)
    private let available = DispatchSemaphore(value: 0)

    func resolve(_ completion: Result<Value, any Error>) {
        result.withLock { result in
            guard result == nil else { return }
            result = completion
            available.signal()
        }
    }

    func wait(until deadline: DispatchTime) -> Result<Value, any Error>? {
        guard available.wait(timeout: deadline) == .success else { return nil }
        return result.withLock { $0 }
    }
}
#endif
