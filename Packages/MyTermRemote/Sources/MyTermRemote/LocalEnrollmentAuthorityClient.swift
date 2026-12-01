#if os(macOS)
import CryptoKit
import Darwin
import Foundation

public actor LocalEnrollmentAuthorityClient {
    private enum Operation: String {
        case authorityIdentity = "authority-identity"
        case accountBinding = "account-binding"
        case configureAuthority = "configure-authority"
        case authorityRequest = "authority-request"
    }

    private struct AuthorityRequest: Encodable {
        let operation: String
        var request: SignedAccountEnrollment?
        var presentation: ServerEnrollmentPresentation?
        var after: Int64?
        var scope: MembershipEventScope?
    }

    private struct DeploymentExport: Encodable {
        let operation = "export-deployment"
        let request: SignedAccountEnrollment
        let pinnedAnchor: String
        let holderSeed: String
        let destination: String
    }

    private struct DeploymentExportResult: Decodable {
        enum Status: String, Decodable {
            case destinationExists = "destination-exists"
            case destinationUnavailable = "destination-unavailable"
            case issued
        }

        let status: Status
        let certificate: SignedAccountEnrollment?
        let fileConfirmed: Bool?
    }

    private struct MembershipEventScope: Encodable {
        let account: String
        let digest: String
    }

    private let executable: URL
    private let stateDirectory: URL
    private let processTimeout: Duration

    public init(executable: URL, stateDirectory: URL) {
        self.init(executable: executable, stateDirectory: stateDirectory, processTimeout: .seconds(15))
    }

    init(executable: URL, stateDirectory: URL, processTimeout: Duration) {
        self.executable = executable
        self.stateDirectory = stateDirectory
        self.processTimeout = processTimeout
    }

    public func bootstrap(firstClient: Curve25519.Signing.PrivateKey) throws -> EnrollmentAccountBinding {
        let client = EnrollmentSigningIdentity(firstClient.publicKey)
        let saved: EnrollmentAccountBinding? = try run(.accountBinding)
        let binding: EnrollmentAccountBinding
        if let saved {
            _ = try saved.verifiedAuthority(pinnedAnchor: saved.anchor)
            let genesis = try saved.genesis.read(EnrollmentAccountGenesis.self)
            guard genesis.firstClient == client else { throw AccountEnrollmentError.wrongAccount }
            binding = saved
        } else {
            let authority: EnrollmentSigningIdentity = try run(.authorityIdentity)
            let genesis = EnrollmentAccountGenesis(firstClient: client, authority: authority)
            binding = try EnrollmentAccountGenesis.binding(from: SignedAccountEnrollment(genesis, signer: firstClient))
        }
        let configured: String = try run(.configureAuthority, input: binding)
        guard configured == binding.anchor else { throw AccountEnrollmentError.wrongAccount }
        return binding
    }

    public func savedBinding(pinnedAnchor: String) throws -> EnrollmentAccountBinding {
        let saved: EnrollmentAccountBinding? = try run(.accountBinding)
        guard let saved else { throw AccountEnrollmentError.localAuthorityFailed }
        _ = try saved.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        return saved
    }

    public func exportDeploymentCredential(
        signedBy approver: Curve25519.Signing.PrivateKey, binding: EnrollmentAccountBinding,
        pinnedAnchor: String, lifetimeSeconds: Int64? = nil, to destination: URL
    ) throws -> ServerEnrollmentCredential {
        _ = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        guard destination.isFileURL, destination.path.hasPrefix("/") else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let holder = Curve25519.Signing.PrivateKey()
        let request = IssueEnrollmentCredential(
            account: pinnedAnchor, creator: EnrollmentSigningIdentity(approver.publicKey),
            holder: EnrollmentSigningIdentity(holder.publicKey), mode: .reusable, lifetimeSeconds: lifetimeSeconds
        )
        let signed = try SignedAccountEnrollment(request, signer: approver)
        let id = try signed.digest(IssueEnrollmentCredential.self)
        let result: DeploymentExportResult = try run(.authorityRequest, input: DeploymentExport(
            request: signed, pinnedAnchor: pinnedAnchor, holderSeed: holder.rawRepresentation.enrollmentBase64,
            destination: destination.path
        ), uncertainExportID: id)
        switch result.status {
        case .destinationExists: throw AccountEnrollmentError.deploymentDestinationExists
        case .destinationUnavailable: throw AccountEnrollmentError.deploymentDestinationUnavailable
        case .issued: break
        }
        guard let certificate = result.certificate, let fileConfirmed = result.fileConfirmed,
              let issued = try? ServerEnrollmentCredential.verified(certificate, binding: binding, pinnedAnchor: pinnedAnchor),
              issued.mode == request.mode, issued.holder == request.holder, issued.creator == request.creator,
              issued.id == id else {
            throw AccountEnrollmentError.deploymentExportUncertain(id)
        }
        guard fileConfirmed else { throw AccountEnrollmentError.deploymentFileNotConfirmed(id) }
        return issued
    }

    public func issue(_ request: SignedAccountEnrollment) throws -> SignedAccountEnrollment {
        try run(.authorityRequest, input: AuthorityRequest(operation: "issue", request: request))
    }

    public func redeem(_ presentation: ServerEnrollmentPresentation) throws -> SignedAccountEnrollment {
        try run(.authorityRequest, input: AuthorityRequest(operation: "redeem", presentation: presentation))
    }

    public func manage(_ request: SignedAccountEnrollment) throws -> SignedAccountEnrollment {
        try run(.authorityRequest, input: AuthorityRequest(operation: "manage", request: request))
    }

    public func events(after sequence: Int64) throws -> [SignedAccountEnrollment] {
        try run(.authorityRequest, input: AuthorityRequest(operation: "events", after: sequence))
    }

    func events(after checkpoint: EnrollmentMembershipCheckpoint, pinnedAnchor: String) throws -> [SignedAccountEnrollment] {
        try run(.authorityRequest, input: AuthorityRequest(operation: "events", after: checkpoint.sequence,
            scope: MembershipEventScope(account: pinnedAnchor, digest: checkpoint.digest)))
    }

    private func run<T: Decodable>(
        _ operation: Operation, input: (any Encodable)? = nil, uncertainExportID: String? = nil
    ) throws -> T {
        guard executable.isFileURL, stateDirectory.isFileURL else { throw AccountEnrollmentError.localAuthorityFailed }
        let bytes = try input.map { try JSONEncoder().encode($0) } ?? Data()
        guard bytes.count <= 96 * 1024 else { throw AccountEnrollmentError.invalidArtifact }
        let process = Process()
        let request = Pipe()
        let response = Pipe()
        let writer = request.fileHandleForWriting
        let reader = response.fileHandleForReading
        let inputFD = writer.fileDescriptor
        let outputFD = reader.fileDescriptor
        guard fcntl(inputFD, F_SETNOSIGPIPE, 1) == 0,
              fcntl(inputFD, F_SETFL, O_NONBLOCK) == 0,
              fcntl(outputFD, F_SETFL, O_NONBLOCK) == 0 else {
            throw AccountEnrollmentError.localAuthorityFailed
        }
        let completion = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = ["enrollment", operation.rawValue, stateDirectory.path]
        process.standardInput = request
        process.standardOutput = response
        process.terminationHandler = { @Sendable _ in completion.signal() }
        try process.run()
        defer {
            // The helper can be stuck inside a filesystem operation. Do not wait for
            // shutdown here or a blocked mount can hold the per-account operation turn.
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        }
        let deadline = ContinuousClock.now.advanced(by: processTimeout)
        do {
            try bytes.withUnsafeBytes { buffer in
                guard let start = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    try Self.waitForPipe(inputFD, events: POLLOUT, until: deadline)
                    let count = Darwin.write(inputFD, start.advanced(by: offset), buffer.count - offset)
                    if count > 0 { offset += count }
                    else if count == 0 || !Self.retryablePipeError { throw AccountEnrollmentError.localAuthorityFailed }
                }
            }
            try writer.close()

            var result = Data()
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                try Self.waitForPipe(outputFD, events: POLLIN, until: deadline)
                let count = Darwin.read(outputFD, &chunk, chunk.count)
                if count == 0 { break }
                if count < 0 {
                    guard Self.retryablePipeError else { throw AccountEnrollmentError.localAuthorityFailed }
                    continue
                }
                // A membership page can carry 128 signed statements.
                guard result.count + count <= 8 * 1024 * 1024 else { throw AccountEnrollmentError.invalidArtifact }
                result.append(contentsOf: chunk.prefix(count))
            }
            let wait = ContinuousClock.now.duration(to: deadline).components
            let nanoseconds = wait.seconds * 1_000_000_000 + wait.attoseconds / 1_000_000_000
            guard completion.wait(timeout: .now() + .nanoseconds(max(0, Int(nanoseconds)))) == .success,
                  process.terminationStatus == 0 else {
                throw AccountEnrollmentError.localAuthorityFailed
            }
            return try JSONDecoder().decode(T.self, from: result)
        } catch {
            if let uncertainExportID { throw AccountEnrollmentError.deploymentExportUncertain(uncertainExportID) }
            throw error
        }
    }

    private static func waitForPipe(_ fd: Int32, events: Int32, until deadline: ContinuousClock.Instant) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = remaining.seconds * 1_000 + remaining.attoseconds / 1_000_000_000_000_000
            guard milliseconds >= 0, ContinuousClock.now < deadline else {
                throw AccountEnrollmentError.localAuthorityFailed
            }
            let result = poll(&descriptor, 1, Int32(milliseconds + 1))
            if result > 0 { return }
            guard result == 0 || errno == EINTR else { throw AccountEnrollmentError.localAuthorityFailed }
        }
    }

    private static var retryablePipeError: Bool { errno == EINTR || errno == EAGAIN }
}
#endif
