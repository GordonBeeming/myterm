import CryptoKit
import Foundation

/// The secret entered at the approving endpoint during account approval.
public struct EndpointApprovalCode: Sendable, CustomStringConvertible {
    private static let digitCount = 8

    public let digits: String

    public init?(_ digits: String) {
        guard digits.utf8.count == Self.digitCount,
              digits.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        self.digits = digits
    }

    fileprivate init() {
        let value = String(UInt32.random(in: 0..<100_000_000))
        digits = String(repeating: "0", count: Self.digitCount - value.count) + value
    }

    public var description: String { "EndpointApprovalCode(<redacted>)" }
}

public final class EndpointApprovalAttempt: CustomStringConvertible {
    public let code: EndpointApprovalCode

    /// The relay can correlate the exchange with this independently generated identifier.
    public let rendezvousID: String
    private let role: EndpointApprovalPAKE.Role
    private let started = ContinuousClock.now
    private var attempts = 0
    private var completed = false
    private var exchange: EndpointApprovalPAKE?

    public init() {
        code = EndpointApprovalCode()
        rendezvousID = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64URL }
        role = .applicant
    }

    public init(approving rendezvousID: String, code: EndpointApprovalCode) throws {
        guard let request = Data(base64URL: rendezvousID), request.count == 32,
              request.base64URL == rendezvousID else { throw RemoteError.invalidMessage }
        self.rendezvousID = rendezvousID
        self.code = code
        role = .approver
    }

    public func beginExchange(binding: EndpointApprovalBinding) throws -> Data {
        try requireLiveRequest()
        guard attempts < 5, rendezvousID == binding.rendezvousID else { throw RemoteError.invalidMessage }
        attempts += 1
        exchange = nil
        let next = try EndpointApprovalPAKE(role: role, code: code, binding: binding)
        exchange = next
        return next.message
    }

    public func confirmation(for peerMessage: Data) throws -> Data {
        try requireLiveRequest()
        guard let exchange else { throw RemoteError.invalidMessage }
        return try exchange.confirmation(for: peerMessage)
    }

    public func verifyPeer(_ peerConfirmation: Data) throws -> ConfirmedEndpointApproval {
        try requireLiveRequest()
        guard let exchange else { throw RemoteError.invalidMessage }
        defer { self.exchange = nil }
        let confirmed = try exchange.verifyPeer(peerConfirmation)
        completed = true
        return confirmed
    }

    private func requireLiveRequest() throws {
        guard !completed else { throw RemoteError.replayedMessage }
        guard started.duration(to: .now) < .seconds(300) else {
            exchange = nil
            throw RemoteError.expiredPairing
        }
    }

    public var description: String { "EndpointApprovalAttempt(<redacted>)" }
}
