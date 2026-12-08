import Darwin
import Foundation
import XCTest
@testable import MyTerm

final class NativeBrowserDestinationPolicyTests: XCTestCase {
    func testPublicAndProhibitedAddressClasses() {
        for address in ["8.8.8.8", "1.1.1.1", "93.184.216.34", "2606:4700:4700::1111", "2001:4860:4860::8888"] {
            XCTAssertTrue(NativeBrowserDestinationPolicy.isPublic(address), address)
        }
        for address in ["0.0.0.0", "0.1.2.3", "10.0.0.1", "100.64.0.1", "127.0.0.1", "169.254.169.254", "172.16.0.1", "172.31.255.255", "192.168.0.1", "192.0.0.1", "192.0.2.1", "198.18.0.1", "198.51.100.1", "203.0.113.1", "224.0.0.1", "255.255.255.255", "::", "::1", "::ffff:127.0.0.1", "::ffff:8.8.8.8", "fc00::1", "fe80::1", "ff02::1", "2001:db8::1", "2001::1", "2002:0808:0808::1", "3ffe::1", "3fff::1", "localhost", "8.8.8.8%en0"] {
            XCTAssertFalse(NativeBrowserDestinationPolicy.isPublic(address), address)
        }
    }

    func testMixedAnswersAndLocalInterfaceAddressesAreRejected() async throws {
        for answers in [["8.8.8.8", "127.0.0.1"], ["8.8.8.8", "192.168.0.1"], ["2606:4700::1", "::ffff:169.254.169.254"]] {
            let policy = NativeBrowserDestinationPolicy(lookup: { _ in answers }, interfaces: { [] })
            do { _ = try await policy.resolve(host: "attacker.example", port: 443); XCTFail("Mixed DNS answers accepted") }
            catch NativeBrowserDestinationPolicy.Rejection.prohibitedAddress { }
        }
        let local = NativeBrowserDestinationPolicy(lookup: { _ in ["8.8.8.8"] }, interfaces: { ["8.8.8.8"] })
        do { _ = try await local.resolve(host: "public.example", port: 443); XCTFail("Local interface accepted") }
        catch NativeBrowserDestinationPolicy.Rejection.prohibitedAddress { }
    }

    func testNumericPinAndRevalidationPreventRebinding() async throws {
        actor Answers {
            var calls = 0
            func lookup() -> [String] {
                calls += 1
                return calls == 1 ? ["8.8.8.8"] : ["127.0.0.1"]
            }
        }
        let answers = Answers()
        let policy = NativeBrowserDestinationPolicy(lookup: { _ in await answers.lookup() }, interfaces: { [] })
        let vetted = try await policy.resolve(host: "rebind.example", port: 443)
        XCTAssertEqual(vetted.0, "8.8.8.8", "The socket must use this numeric pin, never the hostname")
        XCTAssertEqual(vetted.1, 443)
        let firstCount = await answers.calls
        XCTAssertEqual(firstCount, 1)
        do { _ = try await policy.resolve(host: "rebind.example", port: 443); XCTFail("Rebound private address accepted") }
        catch NativeBrowserDestinationPolicy.Rejection.prohibitedAddress { }
        let secondCount = await answers.calls
        XCTAssertEqual(secondCount, 2)
    }

    // MARK: Local anchor

    private func bytes(_ address: String) -> Data {
        var v4 = in_addr()
        precondition(inet_pton(AF_INET, address, &v4) == 1)
        return withUnsafeBytes(of: v4) { Data($0) }
    }

    private func policy(answers: [String: [String]] = [:]) -> NativeBrowserDestinationPolicy {
        NativeBrowserDestinationPolicy(lookup: { host in answers[host] ?? [host] }, interfaces: { [] })
    }

    private func assertRefused(_ policy: NativeBrowserDestinationPolicy, host: String, port: UInt16 = 3000,
                               anchor: NativeBrowserDestinationPolicy.LocalAnchor,
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await policy.resolve(host: host, port: port, anchor: anchor)
            XCTFail("\(host) accepted", file: file, line: line)
        } catch NativeBrowserDestinationPolicy.Rejection.prohibitedAddress {
        } catch {
            XCTFail("Unexpected \(error) for \(host)", file: file, line: line)
        }
    }

    func testAnchorClassifiesPaneURLs() async {
        let policy = policy(answers: [
            "nas.lan": ["192.168.1.20"],
            "mixed.example": ["192.168.1.20", "8.8.8.8"],
            "public.example": ["8.8.8.8"],
        ])
        let cases: [(String, NativeBrowserDestinationPolicy.LocalAnchor)] = [
            ("http://localhost:3000/", .loopback),
            ("http://app.localhost/", .loopback),
            ("http://127.0.0.1:5173/", .loopback),
            ("http://127.1/", .loopback),
            ("http://0x7f.0.0.1/", .loopback),
            ("http://2130706433/", .loopback),
            ("http://[::1]:8080/", .loopback),
            ("http://192.168.1.20:8080/", .address([bytes("192.168.1.20")])),
            ("http://nas.lan/", .address([bytes("192.168.1.20")])),
            ("http://mixed.example/", .none),
            ("http://public.example/", .none),
            ("https://8.8.8.8/", .none),
            ("file:///tmp/index.html", .none),
            ("ftp://192.168.1.20/", .none),
        ]
        for (text, expected) in cases {
            guard let url = URL(string: text) else { XCTFail(text); continue }
            let anchor = await policy.anchor(for: url)
            XCTAssertEqual(anchor, expected, text)
        }
    }

    func testPublicAnchorStillRefusesEveryLocalDestination() async {
        let policy = policy(answers: ["rebind.example": ["192.168.1.20"]])
        for host in ["localhost", "127.0.0.1", "192.168.1.20", "rebind.example"] {
            await assertRefused(policy, host: host, anchor: .none)
        }
        let local = NativeBrowserDestinationPolicy(lookup: { _ in ["127.0.0.1"] }, interfaces: { [] })
        await assertRefused(local, host: "localhost", anchor: .none)
    }

    func testAddressAnchorAllowsItsHostOnAnyPort() async throws {
        let policy = policy(answers: ["nas.lan": ["192.168.1.20"]])
        let anchor = NativeBrowserDestinationPolicy.LocalAnchor.address([bytes("192.168.1.20")])
        for port: UInt16 in [80, 3000, 65_535] {
            let literal = try await policy.resolve(host: "192.168.1.20", port: port, anchor: anchor)
            XCTAssertEqual(literal.0, "192.168.1.20")
            XCTAssertEqual(literal.1, port)
        }
        let named = try await policy.resolve(host: "nas.lan", port: 9000, anchor: anchor)
        XCTAssertEqual(named.0, "192.168.1.20", "A name must resolve to the pinned numeric address")
    }

    func testAddressAnchorRefusesOtherHostsAndMixedAnswers() async {
        let policy = policy(answers: [
            "mixed.example": ["192.168.1.20", "8.8.8.8"],
            "twin.lan": ["192.168.1.20", "192.168.1.21"],
        ])
        let anchor = NativeBrowserDestinationPolicy.LocalAnchor.address([bytes("192.168.1.20")])
        for host in ["192.168.1.21", "mixed.example", "twin.lan", "127.0.0.1", "10.0.0.1"] {
            await assertRefused(policy, host: host, anchor: anchor)
        }
    }

    func testLoopbackAnchorRefusesPrivateAddresses() async throws {
        let policy = policy()
        for host in ["192.168.1.20", "10.0.0.1", "169.254.169.254"] {
            await assertRefused(policy, host: host, anchor: .loopback)
        }
        let allowed = try await policy.resolve(host: "127.0.0.1", port: 5173, anchor: .loopback)
        XCTAssertEqual(allowed.0, "127.0.0.1")
        XCTAssertEqual(allowed.1, 5173)
        let v6 = try await policy.resolve(host: "::1", port: 5173, anchor: .loopback)
        XCTAssertEqual(v6.0, "::1")
    }

    func testAddressAnchorIsPinnedAtCreationNotRelookedUp() async throws {
        let anchored = NativeBrowserDestinationPolicy(lookup: { _ in ["192.168.1.20"] }, interfaces: { [] })
        let url = try XCTUnwrap(URL(string: "http://nas.lan/"))
        let anchor = await anchored.anchor(for: url)
        let rebound = NativeBrowserDestinationPolicy(lookup: { _ in ["192.168.1.99"] }, interfaces: { [] })
        await assertRefused(rebound, host: "nas.lan", anchor: anchor)
    }
}
