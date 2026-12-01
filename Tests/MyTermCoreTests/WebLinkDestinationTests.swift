import XCTest
@testable import MyTermCore

final class WebLinkDestinationTests: XCTestCase {
    func testBrowserRulesMatchExactDomainsAndPathSegments() throws {
        let safari = WebLinkDestination.application(bundleIdentifier: "com.apple.Safari")
        let preferences = TerminalPreferences(webLinkRules: [
            WebLinkRule(domain: "EXAMPLE.com.", destination: .systemDefaultBrowser),
            WebLinkRule(domain: "example.com", pathPrefix: "/docs/", destination: safari),
            WebLinkRule(domain: "example.com", pathPrefix: "/docs/private", destination: .myterm),
            WebLinkRule(domain: "example.com", pathPrefix: "/docs", destination: .myterm),
            WebLinkRule(domain: "example.com", pathPrefix: "docs", destination: .myterm),
            WebLinkRule(domain: "https://example.net", destination: safari),
            WebLinkRule(domain: "bücher.example", destination: safari),
        ])
        let cases: [(String, WebLinkDestination)] = [
            ("https://example.com:8080", .systemDefaultBrowser),
            ("http://example.com/docs?x=1#heading", safari),
            ("https://example.com/%64ocs/intro", safari),
            ("https://example.com/docs/private/intro", .myterm),
            ("https://example.com/docs2", .systemDefaultBrowser),
            ("https://example.com/Docs", .systemDefaultBrowser),
            ("https://example.com/docs%2Fprivate", .systemDefaultBrowser),
            ("https://example.com/docs/%2e%2e/intro", .systemDefaultBrowser),
            ("https://sub.example.com/docs", .myterm),
            ("https://example.net/docs", .myterm),
            ("https://example.com@unrelated.example/docs", .myterm),
            ("https://xn--bcher-kva.example/", safari),
            ("ftp://example.com/docs", .myterm),
        ]
        for (address, destination) in cases {
            XCTAssertEqual(preferences.webLinkDestination(for: try XCTUnwrap(URL(string: address))), destination, address)
        }
    }

    func testBrowserRulesPersistAndAllowAnEmptyScopedOverride() throws {
        let rules = [WebLinkRule(domain: "example.com", pathPrefix: "/docs", destination: .systemDefaultBrowser)]
        let base = TerminalPreferences(webLinkRules: rules)
        let decoded = try JSONDecoder().decode(TerminalPreferences.self, from: JSONEncoder().encode(base))
        XCTAssertEqual(decoded.normalized().webLinkRules, rules)
        XCTAssertTrue(try JSONDecoder().decode(TerminalPreferences.self, from: Data("{}".utf8)).webLinkRules.isEmpty)

        var overrides = TerminalPreferencesOverrides()
        XCTAssertEqual(overrides.applying(to: decoded).webLinkRules, rules)
        overrides.webLinkRules = []
        let decodedOverrides = try JSONDecoder().decode(
            TerminalPreferencesOverrides.self, from: JSONEncoder().encode(overrides)
        )
        XCTAssertEqual(decodedOverrides.applying(to: decoded).webLinkRules, [])
    }

    func testUndecodablePathsOnlyMatchDomainRules() throws {
        let pathRule = WebLinkRule(domain: "example.com", pathPrefix: "/%25FF", destination: .myterm)
        let invalidRule = WebLinkRule(domain: "example.com", pathPrefix: "/%FF", destination: .myterm)
        let invalidURL = try XCTUnwrap(URL(string: "https://example.com/%FF"))
        let literalURL = try XCTUnwrap(URL(string: "https://example.com/%25FF"))
        let app = WebLinkDestination.application(bundleIdentifier: "com.apple.Safari")
        var settings = TerminalPreferences(webLinkDestination: app, webLinkRules: [pathRule, invalidRule])

        XCTAssertFalse(invalidRule.hasValidPath)
        XCTAssertEqual(settings.webLinkDestination(for: invalidURL), app)
        XCTAssertEqual(settings.webLinkDestination(for: literalURL), .myterm)

        settings.webLinkRules.append(WebLinkRule(domain: "example.com", destination: .systemDefaultBrowser))
        XCTAssertEqual(settings.webLinkDestination(for: invalidURL), .systemDefaultBrowser)
    }

    func testDestinationSurvivesACodingRoundTrip() throws {
        let destinations: [WebLinkDestination] = [
            .myterm,
            .systemDefaultBrowser,
            .application(bundleIdentifier: "com.apple.Safari"),
        ]
        for destination in destinations {
            let data = try JSONEncoder().encode(destination)
            XCTAssertEqual(try JSONDecoder().decode(WebLinkDestination.self, from: data), destination)
        }
    }

    func testUnreadableDestinationsFallBackToMyTerm() throws {
        let cases = [
            #"{"type":"unknownFuture"}"#,
            #"{"type":"application"}"#,
            #"{"type":"application","bundleIdentifier":"   "}"#,
            #"{}"#,
        ]
        for json in cases {
            let destination = try JSONDecoder().decode(
                WebLinkDestination.self,
                from: Data(json.utf8)
            )
            XCTAssertEqual(destination, .myterm, "Expected \(json) to decode as myterm")
        }
    }

    func testPreferencesDefaultToMyTermAndKeepTheChosenBrowser() throws {
        XCTAssertEqual(TerminalPreferences.default.webLinkDestination, .myterm)
        XCTAssertTrue(TerminalPreferences.default.webLinkDestination.opensInMyTerm)

        var preferences = TerminalPreferences.default
        preferences.webLinkDestination = .application(bundleIdentifier: "com.apple.Safari")
        let data = try JSONEncoder().encode(preferences)
        let decoded = try JSONDecoder().decode(TerminalPreferences.self, from: data)
        XCTAssertEqual(decoded.webLinkDestination, .application(bundleIdentifier: "com.apple.Safari"))
        XCTAssertFalse(decoded.webLinkDestination.opensInMyTerm)
        XCTAssertEqual(decoded.normalized().webLinkDestination, decoded.webLinkDestination)
    }

    func testSettingsWrittenBeforeThisFeatureStillOpenInMyTerm() throws {
        let legacy = #"{"browserDataScope":"workspace","fontSize":12}"#
        let preferences = try JSONDecoder().decode(
            TerminalPreferences.self,
            from: Data(legacy.utf8)
        )
        XCTAssertEqual(preferences.webLinkDestination, .myterm)
    }

    func testAWorkspaceOverridesTheApplicationWideBrowser() throws {
        var base = TerminalPreferences.default
        base.webLinkDestination = .systemDefaultBrowser

        var overrides = TerminalPreferencesOverrides()
        XCTAssertEqual(overrides.applying(to: base).webLinkDestination, .systemDefaultBrowser)

        overrides.webLinkDestination = .myterm
        XCTAssertEqual(overrides.applying(to: base).webLinkDestination, .myterm)

        let data = try JSONEncoder().encode(overrides)
        let decoded = try JSONDecoder().decode(TerminalPreferencesOverrides.self, from: data)
        XCTAssertEqual(decoded.webLinkDestination, .myterm)
    }
}
