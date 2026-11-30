#if os(macOS)
import CryptoKit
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
        let certificate: SignedAccountEnrollment
        let fileConfirmed: Bool
    }

    private struct MembershipEventScope: Encodable {
        let account: String
        let digest: String
    }

    private let executable: URL
    private let stateDirectory: URL

    public init(executable: URL, stateDirectory: URL) {
        self.executable = executable
        self.stateDirectory = stateDirectory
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
        let result: DeploymentExportResult = try run(.authorityRequest, input: DeploymentExport(
            request: signed, pinnedAnchor: pinnedAnchor, holderSeed: holder.rawRepresentation.enrollmentBase64,
            destination: destination.path
        ))
        let issued = try ServerEnrollmentCredential.verified(result.certificate, binding: binding, pinnedAnchor: pinnedAnchor)
        guard issued.mode == request.mode, issued.holder == request.holder, issued.creator == request.creator,
              try issued.id == signed.digest(IssueEnrollmentCredential.self) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        guard result.fileConfirmed else { throw AccountEnrollmentError.deploymentFileNotConfirmed(issued.id) }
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

    private func run<T: Decodable>(_ operation: Operation, input: (any Encodable)? = nil) throws -> T {
        guard executable.isFileURL, stateDirectory.isFileURL else { throw AccountEnrollmentError.localAuthorityFailed }
        let bytes = try input.map { try JSONEncoder().encode($0) } ?? Data()
        guard bytes.count <= 96 * 1024 else { throw AccountEnrollmentError.invalidArtifact }
        let process = Process()
        let request = Pipe()
        let response = Pipe()
        process.executableURL = executable
        process.arguments = ["enrollment", operation.rawValue, stateDirectory.path]
        process.standardInput = request
        process.standardOutput = response
        try process.run()
        let writer = request.fileHandleForWriting
        do {
            try writer.write(contentsOf: bytes)
            try writer.close()
        } catch {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        let result = response.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw AccountEnrollmentError.localAuthorityFailed }
        return try JSONDecoder().decode(T.self, from: result)
    }
}
#endif
