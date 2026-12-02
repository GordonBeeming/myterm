import CryptoKit
import Foundation
import Testing

@testable import MyTermRemote

@Test func endpointApprovalBindingMatchesTheIndependentCanonicalTranscript() throws {
    let applicant = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 6, count: 32))
    let approver = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 5, count: 32))
    let applicantKey = try #require(Data(base64URL: "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU"))
    let approverKey = try #require(Data(base64URL: "BHzyexiNA09-ilI4AwS1GsPAiWnid_IbNaYLSPxHZpl4B3dVENuO0EApPZrGn3Qw27p9reY86YIpngS3nSJ4c9E"))
    let binding = try EndpointApprovalBinding(accountAnchor: String(repeating: "af", count: 32),
        relay: RelayEndpoint(#require(URL(string: "https://relay.example.com"))),
        relayAccountID: #require(UUID(uuidString: "d154eae0-86bc-473a-a384-09c3d27848a5")),
        rendezvousID: Data(repeating: 17, count: 32).base64URL,
        applicant: EnrollmentSigningIdentity(applicant.publicKey), approver: EnrollmentSigningIdentity(approver.publicKey),
        approverRole: .server, applicantAgreementKey: P256.KeyAgreement.PublicKey(x963Representation: applicantKey),
        approverAgreementKey: P256.KeyAgreement.PublicKey(x963Representation: approverKey))
    let digest = try SHA256.hash(data: binding.canonicalBytes()).map { String(format: "%02x", $0) }.joined()
    #expect(digest == "92eb545f67486f59300141ce78e8a5d7564ca7a32455ecb8d209fc779af6eb20")
}

@Test func endpointApprovalPAKEAuthenticatesBothRolesAndConsumesConfirmation() throws {
    let code = try #require(EndpointApprovalCode("00123456"))
    let transcript = try ApprovalFixture().binding()
    let applicant = try EndpointApprovalPAKE(role: .applicant, code: code, binding: transcript)
    let approver = try EndpointApprovalPAKE(role: .approver, code: code, binding: transcript)
    let applicantProof = try applicant.confirmation(for: approver.message)
    let approverProof = try approver.confirmation(for: applicant.message)
    #expect(try applicant.verifyPeer(approverProof).binding == transcript)
    #expect(try approver.verifyPeer(applicantProof).binding == transcript)
    #expect(throws: RemoteError.wrongPeer) { try applicant.verifyPeer(approverProof) }
    #expect(throws: RemoteError.invalidMessage) { try approver.confirmation(for: applicant.message) }
}

@Test func endpointApprovalPAKERejectsBindingAndCodeSubstitutions() throws {
    let fixture = ApprovalFixture()
    let code = try #require(EndpointApprovalCode("00123456"))
    let wrongCode = try #require(EndpointApprovalCode("00123457"))
    let original = try fixture.binding()
    for (peerCode, transcript) in [(wrongCode, original), (code, try fixture.binding(role: .client)),
                                  (code, try fixture.binding(rendezvousID: Data(repeating: 16, count: 32).base64URL))] {
        let applicant = try EndpointApprovalPAKE(role: .applicant, code: code, binding: original)
        let approver = try EndpointApprovalPAKE(role: .approver, code: peerCode, binding: transcript)
        let applicantProof = try applicant.confirmation(for: approver.message)
        let approverProof = try approver.confirmation(for: applicant.message)
        #expect(throws: RemoteError.wrongPeer) { try applicant.verifyPeer(approverProof) }
        #expect(throws: RemoteError.wrongPeer) { try approver.verifyPeer(applicantProof) }
    }
}

@Test func endpointApprovalPAKERejectsReflectedConfirmationWithoutAllowingAnotherGuess() throws {
    let transcript = try ApprovalFixture().binding()
    let code = try #require(EndpointApprovalCode("00123456"))
    let applicant = try EndpointApprovalPAKE(role: .applicant, code: code, binding: transcript)
    let approver = try EndpointApprovalPAKE(role: .approver, code: code, binding: transcript)
    let applicantProof = try applicant.confirmation(for: approver.message)
    let approverProof = try approver.confirmation(for: applicant.message)
    #expect(throws: RemoteError.wrongPeer) { try applicant.verifyPeer(applicantProof) }
    #expect(throws: RemoteError.wrongPeer) { try applicant.verifyPeer(approverProof) }
}

@Test func endpointApprovalAttemptCountsAbandonedExchangesAgainstTheRequestLimit() throws {
    let transcript = try ApprovalFixture().binding()
    let code = try #require(EndpointApprovalCode("00123456"))
    let approver = try EndpointApprovalAttempt(approving: transcript.rendezvousID, code: code)
    for _ in 0..<5 { #expect(try approver.beginExchange(binding: transcript).count == 32) }
    #expect(throws: RemoteError.invalidMessage) { try approver.beginExchange(binding: transcript) }
}

@Test func endpointApprovalHandoffAuthenticatesThirtyTwoBytePinsAndClosesTLS() throws {
    let fixture = ApprovalFixture()
    let transcript = try fixture.binding()
    let code = try #require(EndpointApprovalCode("00123456"))
    let applicant = try EndpointApprovalPAKE(role: .applicant, code: code, binding: transcript)
    let approver = try EndpointApprovalPAKE(role: .approver, code: code, binding: transcript)
    let applicantProof = try applicant.confirmation(for: approver.message)
    let approverProof = try approver.confirmation(for: applicant.message)
    let confirmedApplicant = try applicant.verifyPeer(approverProof)
    let confirmedApprover = try approver.verifyPeer(applicantProof)
    let client = try confirmedApplicant.openTLS(identity: fixture.applicant)
    let server = try confirmedApprover.openTLS(identity: fixture.approver)
    #expect(EnrollmentSigningIdentity(fixture.applicant.publicKey) == transcript.applicant)
    #expect(EnrollmentSigningIdentity(fixture.approver.publicKey) == transcript.approver)
    #expect(throws: RemoteError.replayedMessage) { try confirmedApplicant.openTLS(identity: fixture.applicant) }
    #expect(throws: RemoteError.invalidMessage) { try client.send(Data([0])) }

    var clientStep = try client.pump()
    var serverAuthenticated = false
    for _ in 0..<8 {
        let serverStep = try server.pump(clientStep.outgoing)
        clientStep = try client.pump(serverStep.outgoing)
        serverAuthenticated = serverStep.authenticated
        if serverAuthenticated && clientStep.authenticated && clientStep.outgoing.isEmpty { break }
    }
    #expect(serverAuthenticated && clientStep.authenticated)
    let record = Data("private approval records".utf8)
    try server.send(record)
    let encrypted = try server.pump().outgoing
    #expect(!encrypted.isEmpty && encrypted != record)
    #expect(try client.pump(encrypted).plaintext == record)

    try client.sendApplicantRegistration(expiresAt: Date().addingTimeInterval(30), identity: fixture.applicant,
                                          agreement: fixture.applicantAgreement)
    let signedRegistration = try client.pump().outgoing
    #expect(try server.receiveApplicant(signedRegistration).applicant != nil)

    try client.close()
    #expect(try server.pump(client.pump().outgoing).peerClosed)
    try server.close()
    #expect(try client.pump(server.pump().outgoing).peerClosed)
}

private struct ApprovalFixture {
    let applicant = Curve25519.Signing.PrivateKey()
    let approver = Curve25519.Signing.PrivateKey()
    let applicantAgreement = P256.KeyAgreement.PrivateKey()
    let approverAgreement = P256.KeyAgreement.PrivateKey()
    let accountID = UUID()

    func binding(role: EndpointApprovalBinding.ApproverRole = .server,
                 rendezvousID: String = Data(repeating: 17, count: 32).base64URL) throws -> EndpointApprovalBinding {
        try EndpointApprovalBinding(accountAnchor: String(repeating: "af", count: 32),
            relay: RelayEndpoint(#require(URL(string: "https://relay.example.com"))),
            relayAccountID: accountID, rendezvousID: rendezvousID,
            applicant: EnrollmentSigningIdentity(applicant.publicKey), approver: EnrollmentSigningIdentity(approver.publicKey),
            approverRole: role, applicantAgreementKey: applicantAgreement.publicKey, approverAgreementKey: approverAgreement.publicKey)
    }
}
