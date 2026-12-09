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
                               file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await policy.resolve(host: host, port: port)
            XCTFail("\(host) accepted", file: file, line: line)
        } catch NativeBrowserDestinationPolicy.Rejection.prohibitedAddress {
        } catch {
            XCTFail("Unexpected \(error) for \(host)", file: file, line: line)
        }
    }

    private var loopbackV6: Data { Data(repeating: 0, count: 15) + Data([1]) }

    func testAnchorClassifiesPaneURLs() throws {
        // A lookup that answers 127.0.0.1 for everything proves no DNS result can earn a grant.
        let policy = NativeBrowserDestinationPolicy(lookup: { _ in ["127.0.0.1"] }, interfaces: { [] })
        let cases: [(String, NativeBrowserDestinationPolicy.LocalAnchor)] = [
            ("http://localhost:3000/", .loopbackName(host: "localhost")),
            ("http://LocalHost./", .loopbackName(host: "localhost")),
            ("http://app.localhost/", .loopbackName(host: "app.localhost")),
            ("http://127.0.0.1:5173/", .literal(host: "127.0.0.1", address: bytes("127.0.0.1"))),
            ("http://127.0.0.2/", .literal(host: "127.0.0.2", address: bytes("127.0.0.2"))),
            ("http://127.1/", .literal(host: "127.1", address: bytes("127.0.0.1"))),
            ("http://0x7f.0.0.1/", .literal(host: "0x7f.0.0.1", address: bytes("127.0.0.1"))),
            ("http://[::1]:8080/", .literal(host: "::1", address: loopbackV6)),
            ("http://192.168.1.20:8080/", .literal(host: "192.168.1.20", address: bytes("192.168.1.20"))),
            ("https://8.8.8.8/", .literal(host: "8.8.8.8", address: bytes("8.8.8.8"))),
            ("http://nas.lan/", .none),
            ("http://rebind.example/", .none),
            ("http://localhost.example.com/", .none),
            ("file:///tmp/index.html", .none),
            ("ftp://192.168.1.20/", .none),
        ]
        for (text, expected) in cases {
            let url = try XCTUnwrap(URL(string: text), text)
            XCTAssertEqual(policy.anchor(for: url), expected, text)
        }
    }

    func testAnchorSuffixClassAndAuthority() throws {
        let policy = policy()
        func anchor(_ text: String) throws -> NativeBrowserDestinationPolicy.LocalAnchor {
            policy.anchor(for: try XCTUnwrap(URL(string: text)))
        }
        XCTAssertTrue(try anchor("http://localhost/").isLoopback)
        XCTAssertTrue(try anchor("http://127.0.0.2/").isLoopback)
        XCTAssertTrue(try anchor("http://[::1]/").isLoopback)
        XCTAssertFalse(try anchor("http://192.168.1.20/").isLoopback)
        XCTAssertEqual(try anchor("http://[::1]:80/").authorityHost, "[::1]")
        XCTAssertEqual(try anchor("http://App.Localhost/").authorityHost, "app.localhost")
        XCTAssertNil(try anchor("http://nas.lan/").authorityHost)
    }

    func testPublicPaneStillRefusesEveryLocalDestination() async {
        let policy = policy(answers: ["rebind.example": ["192.168.1.20"]])
        for host in ["localhost", "127.0.0.1", "192.168.1.20", "rebind.example"] {
            await assertRefused(policy, host: host)
        }
        let local = NativeBrowserDestinationPolicy(lookup: { _ in ["127.0.0.1"] }, interfaces: { [] })
        await assertRefused(local, host: "localhost")
    }

    func testLocalAnchorNeverWidensTheTunnelsRawResolve() async {
        // A pane on a local host reaches that host only through the HTTP forwarder; a raw destination
        // for the same host, on any port, is still refused.
        let policy = policy(answers: ["nas.lan": ["192.168.1.20"], "app.localhost": ["127.0.0.1"]])
        for host in ["192.168.1.20", "nas.lan", "127.0.0.1", "127.0.0.2", "::1", "localhost", "app.localhost"] {
            await assertRefused(policy, host: host)
        }
    }
}
