#if os(macOS)
import CryptoKit
import Foundation
import os
import Testing
@testable import MyTermRemote

struct AccountEnrollmentOfflineTests {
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
}
#endif
