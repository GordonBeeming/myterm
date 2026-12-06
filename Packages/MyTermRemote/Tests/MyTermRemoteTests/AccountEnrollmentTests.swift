import CryptoKit
import Foundation
import os
import Testing
@testable import MyTermRemote

@Test func enrollmentRelayLocationRequiresAnOriginAndAccountSupportedByTheWorker() {
    let account = "e5c488c8-090c-4e9d-aedd-65c1ad59fba9"
    #expect(EnrollmentRelayLocation.accepts(origin: "https://relay.example.com", accountID: account))
    #expect(!EnrollmentRelayLocation.accepts(origin: "https://relay.example.com:8443", accountID: account))
    #expect(!EnrollmentRelayLocation.accepts(origin: "https://localhost", accountID: account))
    #expect(!EnrollmentRelayLocation.accepts(origin: "https://relay.example.com", accountID: "e5c488c8-090c-1e9d-aedd-65c1ad59fba9"))
}

@Test func enrollmentRejectsAmbiguousSignedJSON() throws {
    let key = Curve25519.Signing.PrivateKey()
    let signer = EnrollmentSigningIdentity(key.publicKey)
    let invalid = [
        #"{"enrollmentDigest":"first","enrollmentDigest":"second"}"#,
        #"{ "enrollmentDigest":"first"}"#,
        #"{"enrollmentDigest":"first","unrecognized":"field"}"#,
    ]
    for json in invalid {
        let statement = Data(json.utf8)
        let input = Data("myterm-account-v1:server-enrollment-holder-proof\u{0}".utf8) + statement
        let signature = try key.signature(for: input)
        let envelope = try JSONSerialization.data(withJSONObject: [
            "statement": base64URL(statement), "signature": base64URL(signature),
        ])
        let signed = try JSONDecoder().decode(SignedAccountEnrollment.self, from: envelope)
        #expect(throws: (any Error).self) {
            try signed.verify(EnrollmentHolderProof.self, signer: signer)
        }
    }
}

#if os(macOS)
@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] != nil))
func enrollmentClientApprovalRequiresAnApprovedSignerAndAppliesRemoval() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let authority = LocalEnrollmentAuthorityClient(executable: URL(fileURLWithPath: binary), stateDirectory: temporary)
    defer {
        do { try FileManager.default.removeItem(at: temporary) }
        catch { Issue.record("Could not remove temporary enrollment state: \(error)") }
    }
    let founder = Curve25519.Signing.PrivateKey()
    let applicant = Curve25519.Signing.PrivateKey()
    let founderID = EnrollmentSigningIdentity(founder.publicKey)
    let applicantID = EnrollmentSigningIdentity(applicant.publicKey)
    let binding = try await authority.bootstrap(firstClient: founder)
    let membershipSecrets = EnrollmentTestSecretStore()
    let membership = try EnrollmentMembershipStore(secrets: membershipSecrets, binding: binding, pinnedAnchor: binding.anchor)
    let proof = try SignedAccountEnrollment(ClientApprovalProof(account: binding.anchor,
        applicant: applicantID, approver: founderID, transcriptDigest: String(repeating: "a", count: 64),
        expiresAt: Int64(Date().timeIntervalSince1970) + 60), signer: applicant)

    let selfApproval = try SignedAccountEnrollment(ManageServerEnrollment(account: binding.anchor,
        actor: applicantID, change: .approveClient(proof)), signer: applicant)
    await #expect(throws: AccountEnrollmentError.localAuthorityFailed) {
        _ = try await authority.manage(selfApproval)
    }
    let approval = try SignedAccountEnrollment(ManageServerEnrollment(account: binding.anchor,
        actor: founderID, change: .approveClient(proof)), signer: founder)
    let receipt = try await authority.manage(approval)
    #expect(try await authority.manage(approval) == receipt)
    _ = try await membership.refresh(from: authority)
    #expect(Set(try await membership.approvedClients().map { try $0.id }) == Set([try founderID.id, try applicantID.id]))
    let agreementKey = P256.KeyAgreement.PrivateKey()
    let registration = DirectoryAgreementRegistration(endpoint: applicantID, key: agreementKey.publicKey)
    let substitutedRegistration = try SignedAccountEnrollment(ManageServerEnrollment(account: binding.anchor,
        actor: founderID, change: .registerDirectoryKey(registration)), signer: founder)
    await #expect(throws: AccountEnrollmentError.localAuthorityFailed) {
        _ = try await authority.manage(substitutedRegistration)
    }
    let ownRegistration = try SignedAccountEnrollment(ManageServerEnrollment(account: binding.anchor,
        actor: applicantID, change: .registerDirectoryKey(registration)), signer: applicant)
    await #expect(throws: AccountEnrollmentError.localAuthorityFailed) { _ = try await authority.manage(ownRegistration) }
    _ = try await authority.registerDirectoryKey(binding: binding, role: .client, identity: applicant, agreement: agreementKey)
    _ = try await membership.refresh(from: authority)
    #expect(try await membership.directoryAgreementKeys() == [registration])
    #expect(try registration.agreementPublicKey.x963Representation == agreementKey.publicKey.x963Representation)
    let founderAgreement = P256.KeyAgreement.PrivateKey()
    let founderRegistration = DirectoryAgreementRegistration(endpoint: founderID, key: founderAgreement.publicKey)
    let directory = Data("private directory data".utf8)
    await #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        _ = try await AccountDirectory.prepare(directory, expectedEpoch: 0, membership: membership,
            signingKey: founder, agreementKey: founderAgreement)
    }
    _ = try await authority.registerDirectoryKey(binding: binding, role: .client, identity: founder, agreement: founderAgreement)
    _ = try await membership.refresh(from: authority)
    let preparedDirectory = try await AccountDirectory.prepare(directory, expectedEpoch: 0, membership: membership,
        signingKey: founder, agreementKey: founderAgreement)
    let directoryReceipt = try await authority.issueDirectoryEpoch(preparedDirectory.proposal)
    #expect(try await authority.issueDirectoryEpoch(preparedDirectory.proposal) == directoryReceipt)
    #expect(try await authority.directoryEpoch() == directoryReceipt)
    #expect(try await AccountDirectory.open(preparedDirectory.snapshot, receipt: directoryReceipt, binding: binding,
        pinnedAnchor: binding.anchor, minimumEpoch: 1, membership: membership, endpoint: applicantID, agreementKey: agreementKey) == directory)
    let section = try await AccountDirectory.moveSection(preparedDirectory, receipt: directoryReceipt, binding: binding,
        pinnedAnchor: binding.anchor, membership: membership)
    let sectionJSON = try #require(JSONSerialization.jsonObject(with: section) as? [String: Any])
    let records = try #require(sectionJSON["records"] as? [[String: Any]])
    let encryptedPublication = try #require(records.first?["ciphertext"] as? String)
    #expect(records.count == 1)
    #expect(records.first?["epoch"] as? Int == 1)
    #expect(Data(base64URL: encryptedPublication)?.range(of: directory) == nil)

    let nextDirectory = Data("updated directory data".utf8)
    let next = try await AccountDirectory.prepare(nextDirectory, expectedEpoch: 1, membership: membership,
        signingKey: founder, agreementKey: founderAgreement)
    let nextReceipt = try await authority.issueDirectoryEpoch(next.proposal)
    #expect(try await AccountDirectory.open(next.snapshot, receipt: nextReceipt, binding: binding, pinnedAnchor: binding.anchor,
        minimumEpoch: 1, membership: membership, endpoint: applicantID, agreementKey: agreementKey) == nextDirectory)
    let restarted = try EnrollmentMembershipStore(secrets: membershipSecrets, binding: binding, pinnedAnchor: binding.anchor)
    await #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        _ = try await AccountDirectory.open(preparedDirectory.snapshot, receipt: directoryReceipt, binding: binding,
            pinnedAnchor: binding.anchor, minimumEpoch: 1, membership: restarted, endpoint: applicantID, agreementKey: agreementKey)
    }
    await #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        _ = try await AccountDirectory.moveSection(preparedDirectory, receipt: directoryReceipt, binding: binding,
            pinnedAnchor: binding.anchor, membership: restarted)
    }

    let holder = EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey)
    let issuance = try SignedAccountEnrollment(IssueEnrollmentCredential(account: binding.anchor,
        creator: applicantID, holder: holder, mode: .singleUse), signer: applicant)
    let issued = try await authority.issue(issuance)
    #expect(try ServerEnrollmentCredential.verified(issued, binding: binding, pinnedAnchor: binding.anchor).creator == applicantID)

    let removal = try SignedAccountEnrollment(ManageServerEnrollment(account: binding.anchor,
        actor: founderID, change: .removeIdentity(applicantID)), signer: founder)
    _ = try await authority.manage(removal)
    _ = try await membership.refresh(from: authority)
    #expect(try await membership.approvedClients() == [founderID])
    #expect(try await membership.directoryAgreementKeys() == [founderRegistration])
    await #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        _ = try await AccountDirectory.open(preparedDirectory.snapshot, receipt: directoryReceipt, binding: binding,
            pinnedAnchor: binding.anchor, minimumEpoch: 1, membership: membership, endpoint: applicantID, agreementKey: agreementKey)
    }
    await #expect(throws: AccountEnrollmentError.localAuthorityFailed) {
        _ = try await authority.issue(issuance)
    }
    let newOperation = try SignedAccountEnrollment(ManageServerEnrollment(account: binding.anchor,
        actor: founderID, change: .approveClient(proof)), signer: founder)
    await #expect(throws: AccountEnrollmentError.localAuthorityFailed) {
        _ = try await authority.manage(newOperation)
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] != nil))
func enrollmentSwiftAndRustAgreeAcrossPrivateLocalProvisioning() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer {
        do { try FileManager.default.removeItem(at: temporary) }
        catch { Issue.record("Could not remove temporary enrollment state: \(error)") }
    }
    let authorityDirectory = temporary.appendingPathComponent("authority", isDirectory: true)
    let serverDirectory = temporary.appendingPathComponent("server", isDirectory: true)
    let endpoint = Curve25519.Signing.PrivateKey()
    let holder = Curve25519.Signing.PrivateKey()
    let endpointIdentity = EnrollmentSigningIdentity(endpoint.publicKey)

    let localAuthority = LocalEnrollmentAuthorityClient(executable: URL(fileURLWithPath: binary), stateDirectory: authorityDirectory)
    let binding = try await localAuthority.bootstrap(firstClient: endpoint)
    let authorityIdentity = try binding.verifiedAuthority(pinnedAnchor: binding.anchor)
    let reopened = LocalEnrollmentAuthorityClient(executable: URL(fileURLWithPath: binary), stateDirectory: authorityDirectory)
    #expect(try await reopened.bootstrap(firstClient: endpoint) == binding)
    #expect(try await reopened.relayLocation(binding: binding, pinnedAnchor: binding.anchor) == nil)
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
    let relayAccount = UUID()
    let relayReceipt = try await reopened.initializeRelayLocation(relay: relay, relayAccountID: relayAccount,
        signedBy: endpoint, binding: binding, pinnedAnchor: binding.anchor)
    let savedLocation = try relayReceipt.verify(EnrollmentRelayLocation.self, signer: authorityIdentity)
    #expect(savedLocation.relayOrigin == relay.canonicalOrigin)
    #expect(savedLocation.relayAccountId == relayAccount.uuidString.lowercased())
    #expect(try await localAuthority.relayLocation(binding: binding, pinnedAnchor: binding.anchor) == relayReceipt)
    // An interrupted first run can have the database but no published binding yet.
    try FileManager.default.removeItem(at: authorityDirectory.appendingPathComponent("account.json"))
    #expect(try await reopened.bootstrap(firstClient: endpoint) == binding)
    await #expect(throws: AccountEnrollmentError.wrongAccount) {
        try await reopened.bootstrap(firstClient: Curve25519.Signing.PrivateKey())
    }

    let issue = IssueEnrollmentCredential(account: binding.anchor, creator: endpointIdentity,
                                          holder: EnrollmentSigningIdentity(holder.publicKey), mode: .reusable)
    let issueEnvelope = try SignedAccountEnrollment(issue, signer: endpoint)
    let certificate = try await localAuthority.issue(issueEnvelope)
    let verified = try ServerEnrollmentCredential.verified(certificate, binding: binding, pinnedAnchor: binding.anchor)
    #expect(verified.expiresAt - verified.issuedAt == 30 * 86_400)
    #expect(verified.status(at: verified.expiresAt - 7 * 86_400) == .expiresWithinSevenDays)
    #expect(verified.status(at: verified.expiresAt - 86_400) == .expiresWithinOneDay)
    #expect(verified.status(at: verified.expiresAt) == .expired)
    #expect(throws: AccountEnrollmentError.wrongAccount) {
        try ServerEnrollmentCredential.verified(certificate, binding: binding, pinnedAnchor: String(repeating: "0", count: 64))
    }

    let secretInput = ProvisioningInput(
        binding: binding, pinnedAnchor: binding.anchor, credential: certificate,
        name: "Mac build / Café", holderSeed: base64URL(holder.rawRepresentation)
    )
    let mismatched = ProvisioningInput(binding: binding, pinnedAnchor: String(repeating: "0", count: 64),
                                       credential: certificate, name: secretInput.name, holderSeed: secretInput.holderSeed)
    let rejected = try enrollmentProcess(binary, "prepare-server", serverDirectory, input: mismatched)
    #expect(rejected.status != 0)
    #expect(!FileManager.default.fileExists(atPath: serverDirectory.path))
    let prepared: ProvisioningStatus = try runEnrollment(binary, "prepare-server", serverDirectory, input: secretInput)
    let restarted: ProvisioningStatus = try runEnrollment(binary, "provisioning-status", serverDirectory)
    #expect(prepared == restarted)
    let presentation = try prepared.presentation.verified(binding: binding, pinnedAnchor: binding.anchor)
    #expect(presentation.request.server == prepared.server)
    #expect(presentation.request.name == "Mac build / Café")
    #expect(!presentation.request.relayAccess)
    #expect(prepared.expiryWarning == .active)
    let replacementDirectory = temporary.appendingPathComponent("replacement", isDirectory: true)
    let replacementInput = ProvisioningInput(binding: binding, pinnedAnchor: binding.anchor, credential: certificate,
                                             name: secretInput.name, relayAccess: true, holderSeed: secretInput.holderSeed)
    let replacement: ProvisioningStatus = try runEnrollment(binary, "prepare-server", replacementDirectory, input: replacementInput)
    let replacementRequest = try replacement.presentation.verified(binding: binding, pinnedAnchor: binding.anchor).request
    #expect(replacement.server != prepared.server)
    #expect(replacementRequest.name == presentation.request.name)
    #expect(replacementRequest.relayAccess)

    let receipt = try await localAuthority.redeem(prepared.presentation)
    let event = try receipt.verify(EnrollmentMembershipEvent.self, signer: authorityIdentity)
    #expect(event.account == binding.anchor)
    #expect(event.sequence == 2)
    guard case let .admit(admission) = event.change else {
        Issue.record("Expected a signed server admission")
        return
    }
    #expect(admission.request == presentation.request)
    #expect(admission.confirmedBy == nil)

    let revocation = ManageServerEnrollment(account: binding.anchor, actor: endpointIdentity,
                                            change: .revokeCredential(verified.id))
    let revoked = try await localAuthority.manage(SignedAccountEnrollment(revocation, signer: endpoint))
    #expect(try revoked.verify(EnrollmentMembershipEvent.self, signer: authorityIdentity).change == .revokeCredential(verified.id))
    let retry = try await localAuthority.redeem(prepared.presentation)
    #expect(retry == receipt)
    let membership = try EnrollmentMembershipStore(secrets: EnrollmentTestSecretStore(), binding: binding, pinnedAnchor: binding.anchor)
    try await membership.apply(localAuthority.events(after: 0))
    #expect(await membership.checkpoint.sequence == 3)
    #expect(try await membership.servers().map(\.request) == [presentation.request])

    let database = authorityDirectory.appendingPathComponent("authority/enrollment.sqlite3")
    try FileManager.default.removeItem(at: database)
    await #expect(throws: AccountEnrollmentError.localAuthorityFailed) {
        try await reopened.bootstrap(firstClient: endpoint)
    }
    #expect(!FileManager.default.fileExists(atPath: database.path))
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] != nil))
func exportedDeploymentCredentialProvisionsIndependentServersWithoutAnOnlineAuthority() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer {
        do { try FileManager.default.removeItem(at: temporary) }
        catch { Issue.record("Could not remove temporary enrollment state: \(error)") }
    }
    let directory = temporary.appendingPathComponent("authority")
    let executable = URL(fileURLWithPath: binary)
    let authority = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: directory)
    let approver = Curve25519.Signing.PrivateKey()
    let binding = try await authority.bootstrap(firstClient: approver)
    let destination = temporary.appendingPathComponent("deployment.json")
    let credential = try await authority.exportDeploymentCredential(
        signedBy: approver, binding: binding, pinnedAnchor: binding.anchor, to: destination
    )
    #expect(credential.mode == .reusable)
    #expect(credential.expiresAt - credential.issuedAt == 2_592_000)
    let file = try Data(contentsOf: destination)
    let permissions = try #require(FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber)
    #expect(permissions.intValue == 0o600)
    await #expect(throws: AccountEnrollmentError.deploymentDestinationExists) {
        try await authority.exportDeploymentCredential(
            signedBy: approver, binding: binding, pinnedAnchor: binding.anchor, to: destination
        )
    }
    #expect(try Data(contentsOf: destination) == file)

    let failedDestination = temporary.appendingPathComponent("missing-parent/credential.json")
    await #expect(throws: AccountEnrollmentError.deploymentDestinationUnavailable) {
        try await authority.exportDeploymentCredential(
            signedBy: approver, binding: binding, pinnedAnchor: binding.anchor,
            lifetimeSeconds: 172_800, to: failedDestination
        )
    }
    #expect(!FileManager.default.fileExists(atPath: failedDestination.path))
    let shared = temporary.appendingPathComponent("shared")
    try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
    try addACL("everyone allow read,file_inherit", to: shared)
    let probe = shared.appendingPathComponent("inherited-acl-probe")
    #expect(FileManager.default.createFile(atPath: probe.path, contents: nil, attributes: [.posixPermissions: 0o600]))
    let attributes = try FileManager.default.attributesOfItem(atPath: probe.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    let metadata = try runFileTool("/bin/ls", arguments: ["-le", probe.path])
    #expect(metadata.contains("group:everyone inherited allow read"))
    try FileManager.default.removeItem(at: probe)
    await #expect(throws: AccountEnrollmentError.deploymentDestinationUnavailable) {
        try await authority.exportDeploymentCredential(
            signedBy: approver, binding: binding, pinnedAnchor: binding.anchor, to: shared.appendingPathComponent("deployment.json")
        )
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: shared.path).isEmpty)
    let blocked = temporary.appendingPathComponent("delete-blocked")
    try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
    try addACL("everyone deny delete,file_inherit", to: blocked)
    defer {
        do {
            for child in try FileManager.default.contentsOfDirectory(atPath: blocked.path) {
                _ = try runFileTool("/bin/chmod", arguments: ["-N", blocked.appendingPathComponent(child).path])
            }
            _ = try runFileTool("/bin/chmod", arguments: ["-N", blocked.path])
        } catch {
            Issue.record("Could not clear the delete-deny ACL from temporary test files: \(error)")
        }
    }
    let blockedDestination = blocked.appendingPathComponent("deployment.json")
    await #expect(throws: AccountEnrollmentError.deploymentDestinationUnavailable) {
        try await authority.exportDeploymentCredential(
            signedBy: approver, binding: binding, pinnedAnchor: binding.anchor, to: blockedDestination
        )
    }
    #expect(!FileManager.default.fileExists(atPath: blockedDestination.path))
    for child in try FileManager.default.contentsOfDirectory(atPath: blocked.path) {
        let info = try FileManager.default.attributesOfItem(atPath: blocked.appendingPathComponent(child).path)
        #expect((info[.size] as? NSNumber)?.intValue == 0)
    }
    let membership = try EnrollmentMembershipStore(
        secrets: EnrollmentTestSecretStore(), binding: binding, pinnedAnchor: binding.anchor
    )
    #expect(try await membership.refresh(from: authority).sequence == 1)
    #expect(try await membership.credentials().map(\.credential) == [credential])
    try FileManager.default.moveItem(at: directory, to: temporary.appendingPathComponent("offline-authority"))

    let first = temporary.appendingPathComponent("first")
    let replacement = temporary.appendingPathComponent("replacement")
    let wrongPin = String(repeating: "0", count: 64)
    let rejected = try provision(executable, to: first, from: file, anchor: wrongPin, name: "Worker")
    #expect(rejected.status != 0)
    #expect(rejected.data.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: first.path))

    let originalStatus = try requireProvisioned(provision(executable, to: first, from: file, anchor: binding.anchor, name: "Worker"))
    let replacementStatus = try requireProvisioned(provision(
        executable, to: replacement, from: file, anchor: binding.anchor, name: "Worker", relay: true
    ))
    #expect(originalStatus.server != replacementStatus.server)
    #expect(originalStatus.expiryWarning == .active)
    let retry = try requireProvisioned(provision(executable, to: first, from: file, anchor: binding.anchor, name: "Worker"))
    #expect(retry == originalStatus)
    let persisted: ProvisioningStatus = try runEnrollment(binary, "provisioning-status", first)
    #expect(persisted == originalStatus)
    let unsafeDirectory = temporary.appendingPathComponent("unsafe-state")
    try FileManager.default.createDirectory(at: unsafeDirectory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    try addACL("everyone allow read,file_inherit", to: unsafeDirectory)
    let unsafeBoot = try provision(executable, to: unsafeDirectory, from: file, anchor: binding.anchor, name: "Worker")
    #expect(unsafeBoot.status != 0)
    #expect(unsafeBoot.data.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: unsafeDirectory.path).isEmpty)

    let restrictedDirectory = temporary.appendingPathComponent("deny-only-state")
    try FileManager.default.createDirectory(at: restrictedDirectory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    try addACL("everyone deny writeattr,file_inherit", to: restrictedDirectory)
    let restricted = try requireProvisioned(provision(
        executable, to: restrictedDirectory, from: file, anchor: binding.anchor, name: "Worker"
    ))
    let restrictedKey = restrictedDirectory.appendingPathComponent("server-signing.key")
    let restrictedMetadata = try runFileTool("/bin/ls", arguments: ["-le", restrictedKey.path])
    #expect(restrictedMetadata.contains("group:everyone inherited deny writeattr"))
    let restrictedAgain = try requireProvisioned(provision(
        executable, to: restrictedDirectory, from: file, anchor: binding.anchor, name: "Worker"
    ))
    #expect(restrictedAgain == restricted)

    let savedKey = first.appendingPathComponent("server-signing.key")
    try addACL("everyone deny delete", to: savedKey)
    defer {
        do { _ = try runFileTool("/bin/chmod", arguments: ["-N", savedKey.path]) }
        catch { Issue.record("Could not clear the ACL from the temporary key: \(error)") }
    }
    let deleteProtectedRetry = try requireProvisioned(provision(
        executable, to: first, from: file, anchor: binding.anchor, name: "Worker"
    ))
    #expect(deleteProtectedRetry == originalStatus)
    try addACL("everyone allow read", to: savedKey)
    let exposed = try provision(executable, to: first, from: file, anchor: binding.anchor, name: "Worker")
    #expect(exposed.status != 0)
    #expect(exposed.data.isEmpty)
    #expect(exposed.diagnostic.contains("requires private storage"))
    let original = try await membership.observe(originalStatus.presentation)
    let next = try await membership.observe(replacementStatus.presentation)
    #expect(original.membership == .provisional)
    #expect(!original.request.relayAccess)
    #expect(next.request.relayAccess)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] != nil))
func firstUseRejectsExpiredDeploymentCredentialsAndPreparedServersCanRetry() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer {
        do { try FileManager.default.removeItem(at: temporary) }
        catch { Issue.record("Could not remove temporary enrollment state: \(error)") }
    }
    let executable = URL(fileURLWithPath: binary)
    let approver = Curve25519.Signing.PrivateKey()
    let authority = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: temporary.appendingPathComponent("authority"))
    let binding = try await authority.bootstrap(firstClient: approver)
    let destination = temporary.appendingPathComponent("deployment.json")
    let credential = try await authority.exportDeploymentCredential(
        signedBy: approver, binding: binding, pinnedAnchor: binding.anchor, lifetimeSeconds: 8, to: destination
    )
    let file = try Data(contentsOf: destination)
    let prepared = temporary.appendingPathComponent("prepared")
    let firstBoot = try requireProvisioned(provision(executable, to: prepared, from: file, anchor: binding.anchor, name: "Worker"))
    let remaining = Double(credential.expiresAt) - Date().timeIntervalSince1970
    if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
    let fresh = temporary.appendingPathComponent("fresh")
    let refused = try provision(executable, to: fresh, from: file, anchor: binding.anchor, name: "Worker")
    #expect(refused.status != 0)
    #expect(refused.data.isEmpty)
    #expect(refused.diagnostic.contains("Deployment credential expired"))
    #expect(!FileManager.default.fileExists(atPath: fresh.path))
    let retry = try requireProvisioned(provision(executable, to: prepared, from: file, anchor: binding.anchor, name: "Worker"))
    #expect(retry.expiryWarning == .expired)
    #expect(retry.server == firstBoot.server)
    #expect(retry.presentation == firstBoot.presentation)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] != nil))
func timedOutDeploymentExportReturnsExactIDWhenAuthorityResponseIsLost() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer {
        do { try FileManager.default.removeItem(at: temporary) }
        catch { Issue.record("Could not remove temporary enrollment state: \(error)") }
    }
    let directory = temporary.appendingPathComponent("authority")
    let nativeExecutable = temporary.appendingPathComponent("native-authority")
    try FileManager.default.createSymbolicLink(at: nativeExecutable, withDestinationURL: URL(fileURLWithPath: binary))
    let wrapper = temporary.appendingPathComponent("unresponsive-authority")
    let script = #"""
        #!/bin/sh
        "${0%/*}/native-authority" "$@" >/dev/null || exit "$?"
        exec /bin/sleep 30
        """#
    try Data(script.utf8).write(to: wrapper)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)

    let approver = Curve25519.Signing.PrivateKey()
    let authority = LocalEnrollmentAuthorityClient(executable: nativeExecutable, stateDirectory: directory)
    let binding = try await authority.bootstrap(firstClient: approver)
    let delayed = LocalEnrollmentAuthorityClient(executable: wrapper, stateDirectory: directory, processTimeout: .seconds(1))
    let destination = temporary.appendingPathComponent("deployment.json")
    let started = ContinuousClock.now
    var uncertainID: String?
    do {
        _ = try await delayed.exportDeploymentCredential(
            signedBy: approver, binding: binding, pinnedAnchor: binding.anchor, to: destination
        )
        Issue.record("The wrapper unexpectedly confirmed the export")
    } catch AccountEnrollmentError.deploymentExportUncertain(let id) {
        uncertainID = id
    }
    #expect(started.duration(to: .now) < .seconds(5))
    let events = try await authority.events(after: 0)
    let signed = try #require(events.first)
    let authorityIdentity = try binding.verifiedAuthority(pinnedAnchor: binding.anchor)
    let event = try signed.verify(EnrollmentMembershipEvent.self, signer: authorityIdentity)
    guard case .issue(let issued) = event.change else {
        Issue.record("Expected the signed issuance event")
        return
    }
    #expect(uncertainID == issued.id)
    #expect(FileManager.default.fileExists(atPath: destination.path))
}

private func addACL(_ entry: String, to item: URL) throws {
    _ = try runFileTool("/bin/chmod", arguments: ["+a", entry, item.path])
}

private func runFileTool(_ tool: String, arguments: [String]) throws -> String {
    let process = Process()
    let response = Pipe()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.standardOutput = response
    try process.run()
    let data = response.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
    return String(decoding: data, as: UTF8.self)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] != nil))
func singleUseEnrollmentKeepsHolderKeysLocalAndRequiresCanonicalAdmission() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer {
        do { try FileManager.default.removeItem(at: temporary) }
        catch { Issue.record("Could not remove temporary enrollment state: \(error)") }
    }
    let executable = URL(fileURLWithPath: binary)
    let authorityDirectory = temporary.appendingPathComponent("authority")
    let authority = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: authorityDirectory)
    let founder = Curve25519.Signing.PrivateKey()
    let binding = try await authority.bootstrap(firstClient: founder)
    let first = temporary.appendingPathComponent("first")
    let other = temporary.appendingPathComponent("other")
    let attemptID = UUID()
    async let firstHolder: EnrollmentSigningIdentity = runEnrollment(binary, "single-use-holder", first, arguments: [attemptID.uuidString])
    async let secondHolder: EnrollmentSigningIdentity = runEnrollment(binary, "single-use-holder", first, arguments: [attemptID.uuidString.lowercased()])
    let (holder, retryHolder) = try await (firstHolder, secondHolder)
    let otherHolder: EnrollmentSigningIdentity = try runEnrollment(binary, "single-use-holder", other, arguments: [attemptID.uuidString])
    #expect(holder == retryHolder)
    #expect(holder != otherHolder)
    await #expect(throws: AccountEnrollmentError.singleUseCredentialInvalidLifetime) {
        _ = try await authority.issueSingleUseEnrollmentFile(
            for: holder, attempt: attemptID, signedBy: founder, binding: binding, pinnedAnchor: binding.anchor, lifetimeSeconds: 1_801
        )
    }
    let issued = try await authority.issueSingleUseEnrollmentFile(
        for: holder, attempt: attemptID, signedBy: founder, binding: binding, pinnedAnchor: binding.anchor
    )
    let issuedAgain = try await authority.issueSingleUseEnrollmentFile(
        for: holder, attempt: attemptID, signedBy: founder, binding: binding, pinnedAnchor: binding.anchor
    )
    #expect(issuedAgain == issued)
    let file = issued.file
    let fields = try #require(JSONSerialization.jsonObject(with: file) as? [String: Any])
    #expect(Set(fields.keys) == ["version", "attempt", "binding", "credential"])
    let certificate = try JSONDecoder().decode(SignedAccountEnrollment.self, from: JSONSerialization.data(
        withJSONObject: try #require(fields["credential"])
    ))
    let credential = try ServerEnrollmentCredential.verified(certificate, binding: binding, pinnedAnchor: binding.anchor)
    #expect(credential == issued.credential)
    #expect(credential.expiresAt - credential.issuedAt == 1_800)
    #expect(credential.mode == .singleUse)
    #expect(credential.holder == holder)
    let copied = try provision(executable, to: other, from: file, anchor: binding.anchor, name: "Worker", operation: "provision-single-use")
    #expect(copied.status != 0)
    #expect(copied.diagnostic.contains("Use the instance state directory that created the holder key"))
    let missing = try provision(executable, to: temporary.appendingPathComponent("missing"), from: file,
                                anchor: binding.anchor, name: "Worker", operation: "provision-single-use")
    #expect(missing.status != 0)
    #expect(missing.diagnostic.contains("Use the instance state directory that created the holder key"))
    let wrongPin = try provision(executable, to: first, from: file, anchor: String(repeating: "0", count: 64),
                                 name: "Worker", operation: "provision-single-use")
    #expect(wrongPin.status != 0)
    let prepared = try requireProvisioned(provision(executable, to: first, from: file, anchor: binding.anchor,
                                                    name: "Worker", operation: "provision-single-use"))
    #expect(prepared.server != holder)
    let retry = try requireProvisioned(provision(executable, to: first, from: file, anchor: binding.anchor,
                                                 name: "Worker", operation: "provision-single-use"))
    #expect(retry == prepared)
    let conflict = try provision(executable, to: first, from: file, anchor: binding.anchor,
                                   name: "Replacement", operation: "provision-single-use")
    #expect(conflict.status != 0)

    let membership = try EnrollmentMembershipStore(
        secrets: EnrollmentTestSecretStore(), binding: binding, pinnedAnchor: binding.anchor
    )
    #expect(try await membership.refresh(from: authority).sequence == 1)
    await #expect(throws: AccountEnrollmentError.freshApprovalRequired) {
        _ = try await membership.observe(prepared.presentation)
    }
    let receipt = try await authority.redeem(prepared.presentation)
    let revoke = ManageServerEnrollment(account: binding.anchor, actor: EnrollmentSigningIdentity(founder.publicKey),
                                        change: .revokeCredential(issued.credential.id))
    _ = try await authority.manage(SignedAccountEnrollment(revoke, signer: founder))
    let reopened = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: authorityDirectory)
    #expect(try await reopened.redeem(prepared.presentation) == receipt)
    #expect(try await membership.refresh(from: reopened).sequence == 3)
    let admitted = try await membership.observe(prepared.presentation)
    #expect(admitted.request.server == prepared.server)
    #expect(!admitted.request.relayAccess)
    #expect(admitted.membership == .canonical)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] != nil), arguments: [true, false])
func singleUseEnrollmentRejectsFirstRedemptionAfterRevocationOrExpiry(revoke: Bool) async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer {
        do { try FileManager.default.removeItem(at: temporary) }
        catch { Issue.record("Could not remove temporary enrollment state: \(error)") }
    }
    let executable = URL(fileURLWithPath: binary)
    let authority = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: temporary.appendingPathComponent("authority"))
    let founder = Curve25519.Signing.PrivateKey()
    let binding = try await authority.bootstrap(firstClient: founder)
    let instance = temporary.appendingPathComponent("instance")
    let attempt = UUID()
    let holder: EnrollmentSigningIdentity = try runEnrollment(binary, "single-use-holder", instance, arguments: [attempt.uuidString])
    let lifetime: Int64? = revoke ? nil : 15
    let issued = try await authority.issueSingleUseEnrollmentFile(
        for: holder, attempt: attempt, signedBy: founder, binding: binding, pinnedAnchor: binding.anchor, lifetimeSeconds: lifetime
    )
    let prepared = try requireProvisioned(provision(executable, to: instance, from: issued.file, anchor: binding.anchor,
                                                    name: "Worker", operation: "provision-single-use"))
    if revoke {
        let request = ManageServerEnrollment(account: binding.anchor, actor: EnrollmentSigningIdentity(founder.publicKey),
                                             change: .revokeCredential(issued.credential.id))
        _ = try await authority.manage(SignedAccountEnrollment(request, signer: founder))
    } else {
        let remaining = Double(issued.credential.expiresAt) + 0.25 - Date().timeIntervalSince1970
        if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
        await #expect(throws: AccountEnrollmentError.singleUseCredentialExpired(issued.credential.id)) {
            _ = try await authority.issueSingleUseEnrollmentFile(
                for: holder, attempt: attempt, signedBy: founder, binding: binding, pinnedAnchor: binding.anchor, lifetimeSeconds: lifetime
            )
        }
        let retry = try requireProvisioned(provision(executable, to: instance, from: issued.file, anchor: binding.anchor,
                                                     name: "Worker", operation: "provision-single-use"))
        #expect(retry.presentation == prepared.presentation)
        #expect(retry.expiryWarning == .expired)
    }
    let membership = try EnrollmentMembershipStore(
        secrets: EnrollmentTestSecretStore(), binding: binding, pinnedAnchor: binding.anchor
    )
    let beforeRedeem = try await membership.refresh(from: authority)
    #expect(beforeRedeem.sequence == (revoke ? 2 : 1))
    await #expect(throws: AccountEnrollmentError.localAuthorityFailed) {
        _ = try await authority.redeem(prepared.presentation)
    }
    #expect(try await membership.refresh(from: authority) == beforeRedeem)
}

private func provision(
    _ executable: URL, to directory: URL, from file: Data, anchor: String, name: String, relay: Bool = false,
    operation: String = "provision-server"
) throws -> (status: Int32, data: Data, diagnostic: String) {
    let process = Process()
    let request = Pipe()
    let response = Pipe()
    let diagnostic = Pipe()
    process.executableURL = executable
    process.arguments = ["enrollment", operation, directory.path, anchor, name] + (relay ? ["--enable-relay"] : [])
    process.standardInput = request
    process.standardOutput = response
    process.standardError = diagnostic
    try process.run()
    try request.fileHandleForWriting.write(contentsOf: file)
    try request.fileHandleForWriting.close()
    let data = response.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, data, String(decoding: diagnostic.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}

private func requireProvisioned(_ result: (status: Int32, data: Data, diagnostic: String)) throws -> ProvisioningStatus {
    try #require(result.status == 0)
    return try JSONDecoder().decode(ProvisioningStatus.self, from: result.data)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] != nil))
func trustedClientRefreshesEnrollmentWarningsAndOrderedRevocationFromRustAuthority() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
    defer {
        do { try FileManager.default.removeItem(at: temporary) }
        catch { Issue.record("Could not remove temporary enrollment state: \(error)") }
    }
    let executable = URL(fileURLWithPath: binary)
    let directory = temporary.appendingPathComponent("authority", isDirectory: true)
    let endpoint = Curve25519.Signing.PrivateKey()
    let creator = EnrollmentSigningIdentity(endpoint.publicKey)
    let authority = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: directory)
    let binding = try await authority.bootstrap(firstClient: endpoint)
    let secrets = EnrollmentTestSecretStore()
    let membership = try EnrollmentMembershipStore(secrets: secrets, binding: binding, pinnedAnchor: binding.anchor)

    let otherAuthority = LocalEnrollmentAuthorityClient(executable: executable,
        stateDirectory: temporary.appendingPathComponent("other-account", isDirectory: true))
    _ = try await otherAuthority.bootstrap(firstClient: endpoint)
    await #expect(throws: AccountEnrollmentError.localAuthorityFailed) {
        try await membership.refresh(from: otherAuthority)
    }
    #expect(await membership.checkpoint.sequence == 0)

    func issue(_ lifetime: Int64, holder: Curve25519.Signing.PrivateKey) async throws -> SignedAccountEnrollment {
        let request = IssueEnrollmentCredential(account: binding.anchor, creator: creator,
            holder: EnrollmentSigningIdentity(holder.publicKey), mode: .reusable, lifetimeSeconds: lifetime)
        return try await authority.issue(SignedAccountEnrollment(request, signer: endpoint))
    }
    let originalHolder = Curve25519.Signing.PrivateKey()
    let original = try await issue(2 * 86_400, holder: originalHolder)
    let replacement = try await issue(12 * 3_600, holder: Curve25519.Signing.PrivateKey())
    let originalCredential = try ServerEnrollmentCredential.verified(original, binding: binding, pinnedAnchor: binding.anchor)
    let replacementCredential = try ServerEnrollmentCredential.verified(replacement, binding: binding, pinnedAnchor: binding.anchor)
    #expect(try await membership.refresh(from: authority).sequence == 2)
    let overlap = try await membership.credentials()
    #expect(overlap.count == 2)
    #expect(overlap.first { $0.credential == originalCredential }?.expiration == .expiresWithinSevenDays)
    #expect(overlap.first { $0.credential == replacementCredential }?.expiration == .expiresWithinOneDay)
    #expect(overlap.allSatisfy { !$0.revoked })

    let restoredDirectory = temporary.appendingPathComponent("old-authority-backup", isDirectory: true)
    try FileManager.default.copyItem(at: directory, to: restoredDirectory)
    let offlineAuthority = temporary.appendingPathComponent("offline-authority", isDirectory: true)
    try FileManager.default.moveItem(at: directory, to: offlineAuthority)
    let input = ProvisioningInput(binding: binding, pinnedAnchor: binding.anchor, credential: original,
        name: "\u{200B}", holderSeed: base64URL(originalHolder.rawRepresentation))
    let serverDirectory = temporary.appendingPathComponent("server", isDirectory: true)
    let server: ProvisioningStatus = try runEnrollment(binary, "prepare-server", serverDirectory, input: input)
    let provisional = try await membership.observe(server.presentation)
    #expect(provisional.membership == .provisional)
    #expect(!provisional.request.relayAccess)
    try FileManager.default.moveItem(at: offlineAuthority, to: directory)

    let revoke = ManageServerEnrollment(account: binding.anchor, actor: creator,
        change: .revokeCredential(originalCredential.id))
    _ = try await authority.manage(SignedAccountEnrollment(revoke, signer: endpoint))
    #expect(try await membership.refresh(from: authority).sequence == 3)
    let reopened = try EnrollmentMembershipStore(secrets: secrets, binding: binding, pinnedAnchor: binding.anchor)
    #expect(try await reopened.refresh(from: authority).sequence == 3)
    let statuses = try await reopened.credentials()
    #expect(statuses.first { $0.credential == originalCredential }?.revoked == true)
    #expect(statuses.first { $0.credential == replacementCredential }?.revoked == false)
    #expect(try await reopened.servers().first?.membership == .freshApprovalRequired)

    let approval = ManageServerEnrollment(account: binding.anchor, actor: creator,
        change: .freshApprove(server.presentation.request))
    _ = try await authority.manage(SignedAccountEnrollment(approval, signer: endpoint))
    #expect(try await reopened.refresh(from: authority).sequence == 4)
    let admission = try #require(try await reopened.servers().first)
    #expect(admission.membership == .canonical)
    #expect(admission.request.server == server.server)
    #expect(admission.request.name == "\u{200B}")

    let restored = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: restoredDirectory)
    await #expect(throws: AccountEnrollmentError.localAuthorityFailed) {
        try await reopened.refresh(from: restored)
    }
    for _ in 0..<2 {
        let divergent = IssueEnrollmentCredential(account: binding.anchor, creator: creator,
            holder: EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey), mode: .reusable)
        _ = try await restored.issue(SignedAccountEnrollment(divergent, signer: endpoint))
    }
    await #expect(throws: AccountEnrollmentError.localAuthorityFailed) {
        try await reopened.refresh(from: restored)
    }
    #expect(await reopened.checkpoint.sequence == 4)
}

private struct ProvisioningInput: Encodable {
    let binding: EnrollmentAccountBinding
    let pinnedAnchor: String
    let credential: SignedAccountEnrollment
    let name: String
    var relayAccess: Bool? = nil
    let holderSeed: String
}

private struct ProvisioningStatus: Decodable, Equatable {
    let server: EnrollmentSigningIdentity
    let expiryWarning: EnrollmentCredentialStatus
    let presentation: ServerEnrollmentPresentation
}

private func runEnrollment<Output: Decodable>(
    _ binary: String, _ operation: String, _ directory: URL, input: (any Encodable)? = nil, arguments: [String] = []
) throws -> Output {
    let result = try enrollmentProcess(binary, operation, directory, input: input, arguments: arguments)
    try #require(result.status == 0)
    return try JSONDecoder().decode(Output.self, from: result.response)
}

private func enrollmentProcess(
    _ binary: String, _ operation: String, _ directory: URL, input: (any Encodable)?, arguments: [String] = []
) throws -> (status: Int32, response: Data) {
    let process = Process()
    let request = Pipe()
    let response = Pipe()
    process.executableURL = URL(fileURLWithPath: binary)
    process.arguments = ["enrollment", operation, directory.path] + arguments
    process.standardInput = request
    process.standardOutput = response
    try process.run()
    if let input {
        try request.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(input))
    }
    try request.fileHandleForWriting.close()
    let data = response.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, data)
}
#endif

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

@Test func enrollmentMembershipRejectsAStaleOrForkedCheckpointAfterRestart() async throws {
    let firstClient = Curve25519.Signing.PrivateKey()
    let authority = Curve25519.Signing.PrivateKey()
    let signer = EnrollmentSigningIdentity(authority.publicKey)
    let genesis = EnrollmentAccountGenesis(firstClient: EnrollmentSigningIdentity(firstClient.publicKey), authority: signer)
    let binding = try EnrollmentAccountGenesis.binding(from: SignedAccountEnrollment(genesis, signer: firstClient))
    let holder = EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey)
    let credential = ServerEnrollmentCredential(account: binding.anchor, id: String(repeating: "a", count: 64),
                                               creator: genesis.firstClient, holder: holder, mode: .reusable,
                                               issuedAt: 100, expiresAt: 200)
    let first = EnrollmentMembershipEvent(account: binding.anchor, sequence: 1, previous: binding.anchor, change: .issue(credential))
    let signedFirst = try SignedAccountEnrollment(first, signer: authority)
    let firstDigest = try signedFirst.digest(EnrollmentMembershipEvent.self)
    let second = EnrollmentMembershipEvent(account: binding.anchor, sequence: 2, previous: firstDigest,
                                           change: .revokeCredential(credential.id))
    let signedSecond = try SignedAccountEnrollment(second, signer: authority)
    let store = EnrollmentTestSecretStore()
    let membership = try EnrollmentMembershipStore(secrets: store, binding: binding, pinnedAnchor: binding.anchor)
    try await membership.apply([signedFirst, signedSecond])

    let restarted = try EnrollmentMembershipStore(secrets: store, binding: binding, pinnedAnchor: binding.anchor)
    #expect(await restarted.checkpoint.sequence == 2)
    await #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try await restarted.apply([signedFirst])
    }
    let fork = EnrollmentMembershipEvent(account: binding.anchor, sequence: 3, previous: firstDigest,
                                         change: .removeIdentity(holder))
    let signedFork = try SignedAccountEnrollment(fork, signer: authority)
    await #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try await restarted.apply([signedFork])
    }
    #expect(await restarted.checkpoint.sequence == 2)
    try await restarted.apply([signedSecond])
}

private final class EnrollmentTestSecretStore: SecretStore, Sendable {
    private let entries = OSAllocatedUnfairLock(initialState: [String: Data]())

    func read(account: String) throws -> Data? { entries.withLock { $0[account] } }
    func write(_ data: Data, account: String) throws { entries.withLock { $0[account] = data } }
    func delete(account: String) throws { entries.withLock { $0[account] = nil } }
}

@Test func enrollmentRevocationReconcilesProvisionalAndCanonicalServersAcrossRestart() async throws {
    let firstClient = Curve25519.Signing.PrivateKey()
    let authority = Curve25519.Signing.PrivateKey()
    let holder = Curve25519.Signing.PrivateKey()
    let genesis = EnrollmentAccountGenesis(firstClient: EnrollmentSigningIdentity(firstClient.publicKey),
                                           authority: EnrollmentSigningIdentity(authority.publicKey))
    let binding = try EnrollmentAccountGenesis.binding(from: SignedAccountEnrollment(genesis, signer: firstClient))
    let credential = ServerEnrollmentCredential(account: binding.anchor, id: String(repeating: "b", count: 64),
                                                creator: genesis.firstClient, holder: EnrollmentSigningIdentity(holder.publicKey),
                                                mode: .reusable, issuedAt: 100, expiresAt: 200)
    let certificate = try SignedAccountEnrollment(credential, signer: authority)
    func prepare(
        server: Curve25519.Signing.PrivateKey = .init(), name: String = "Build Mac"
    ) throws -> ServerEnrollmentPresentation {
        let enrollment = ServerEnrollmentRequest(account: binding.anchor, credential: credential.id,
                                                 server: EnrollmentSigningIdentity(server.publicKey), name: name,
                                                 relayAccess: false)
        let request = try SignedAccountEnrollment(enrollment, signer: server)
        let proof = try EnrollmentHolderProof(enrollmentDigest: request.digest(ServerEnrollmentRequest.self))
        return try ServerEnrollmentPresentation(credential: certificate, request: request,
                                                possession: SignedAccountEnrollment(proof, signer: holder))
    }
    func event(_ sequence: Int64, after previous: SignedAccountEnrollment?, _ change: EnrollmentMembershipChange) throws -> SignedAccountEnrollment {
        let digest = try previous?.digest(EnrollmentMembershipEvent.self) ?? binding.anchor
        return try SignedAccountEnrollment(EnrollmentMembershipEvent(account: binding.anchor, sequence: sequence,
                                                                     previous: digest, change: change), signer: authority)
    }
    let store = EnrollmentTestSecretStore()
    let membership = try EnrollmentMembershipStore(secrets: store, binding: binding, pinnedAnchor: binding.anchor)
    let stale = try EnrollmentMembershipStore(secrets: store, binding: binding, pinnedAnchor: binding.anchor)
    let canonicalServer = Curve25519.Signing.PrivateKey()
    let priorObservation = try prepare(server: canonicalServer, name: "Earlier Build Mac")
    let canonical = try prepare(server: canonicalServer)
    let provisional = try prepare()
    let late = try prepare()
    let canonicalRequest = try ServerEnrollmentRequest.verified(canonical.request, pinnedAnchor: binding.anchor)
    let issue = try event(1, after: nil, .issue(credential))
    let confirmation = try event(2, after: issue, .admit(ServerEnrollmentAdmission(
        request: canonicalRequest, enrollmentDigest: canonical.request.digest(ServerEnrollmentRequest.self), confirmedBy: nil
    )))
    #expect(try await membership.observe(provisional, at: 150).membership == .provisional)
    #expect(try await membership.observe(priorObservation, at: 151).membership == .provisional)
    try await membership.apply([issue, confirmation])
    await #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try await stale.apply([issue])
    }

    let restarted = try EnrollmentMembershipStore(secrets: store, binding: binding, pinnedAnchor: binding.anchor)
    #expect(try await restarted.observe(provisional, at: 201).membership == .provisional)
    await #expect(throws: AccountEnrollmentError.freshApprovalRequired) {
        try await restarted.observe(late, at: 152)
    }
    await #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try await membership.observe(provisional, at: 202)
    }
    let conflictingAdmission = try event(3, after: confirmation, .admit(ServerEnrollmentAdmission(
        request: ServerEnrollmentRequest.verified(priorObservation.request, pinnedAnchor: binding.anchor),
        enrollmentDigest: priorObservation.request.digest(ServerEnrollmentRequest.self), confirmedBy: nil
    )))
    await #expect(throws: AccountEnrollmentError.identityConflict) {
        try await restarted.apply([conflictingAdmission])
    }
    let revocation = try event(3, after: confirmation, .revokeCredential(credential.id))
    try await restarted.apply([revocation])
    #expect(try await restarted.observe(canonical, at: 203).membership == .canonical)
    await #expect(throws: AccountEnrollmentError.identityConflict) {
        try await restarted.observe(priorObservation, at: 203)
    }
    #expect(try await restarted.observe(provisional, at: 204).membership == .freshApprovalRequired)
    let request = try ServerEnrollmentRequest.verified(provisional.request, pinnedAnchor: binding.anchor)
    let approval = try event(4, after: revocation, .admit(ServerEnrollmentAdmission(
        request: request, enrollmentDigest: provisional.request.digest(ServerEnrollmentRequest.self), confirmedBy: genesis.firstClient
    )))
    try await restarted.apply([approval])
    #expect(try await restarted.observe(provisional, at: 205).membership == .canonical)
    let removal = try event(5, after: approval, .removeIdentity(request.server))
    try await restarted.apply([removal])
    await #expect(throws: AccountEnrollmentError.identityRemoved) {
        try await restarted.observe(provisional, at: 206)
    }
    #expect(try await restarted.servers().map(\.request.server) == [canonicalRequest.server])
}
