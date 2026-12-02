import Foundation
import Testing

@testable import MyTermRemote

@Test func endpointApprovalCodePreservesExactlyEightASCIIDigits() throws {
    let code = try #require(EndpointApprovalCode("00123456"))
    #expect(code.digits == "00123456")
    #expect(EndpointApprovalCode("00000000") != nil)

    for malformed in ["1234567", "123456789", "1234567\n", " 1234567", "１２３４５６７８", "1234567a"] {
        #expect(EndpointApprovalCode(malformed) == nil)
    }
}

@Test func endpointApprovalAttemptCreatesACodeAndSeparatePublicRendezvous() throws {
    let attempt = EndpointApprovalAttempt()
    #expect(EndpointApprovalCode(attempt.code.digits) != nil)

    let rendezvous = try #require(Data(base64URL: attempt.rendezvousID))
    #expect(rendezvous.count == 32)
    #expect(rendezvous.base64URL == attempt.rendezvousID)
}

@Test func endpointApprovalAttemptRedactsTheCodeFromDescriptions() {
    let attempt = EndpointApprovalAttempt()
    #expect(!String(describing: attempt).contains(attempt.code.digits))
    #expect(!String(reflecting: attempt).contains(attempt.code.digits))
    #expect(!String(reflecting: attempt.code).contains(attempt.code.digits))
}
