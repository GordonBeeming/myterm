@testable import MyTerm
import MyTermCore
import XCTest

final class SettingsSearchTests: XCTestCase {
    func testEmptyQueryHasNoResults() {
        XCTAssertTrue(SettingsSearch.results(for: "").isEmpty)
        XCTAssertTrue(SettingsSearch.results(for: "   ").isEmpty)
    }

    func testFindsSettingByTitleInItsSection() {
        let results = SettingsSearch.results(for: "scrollback")
        XCTAssertEqual(results.map(\.section), [.terminal])
        XCTAssertEqual(results.first?.entries.map(\.title), ["Scrollback lines"])
        XCTAssertEqual(results.first?.entries.first?.card, "Behavior")
    }

    func testFindsSettingByKeyword() {
        let titles = SettingsSearch.results(for: "solarized").flatMap(\.entries).map(\.title)
        XCTAssertEqual(titles, ["Color theme"])
    }

    func testEveryWordMustMatch() {
        let titles = SettingsSearch.results(for: "cursor blink").flatMap(\.entries).map(\.title)
        XCTAssertEqual(titles, ["Blink cursor"])
    }

    func testMatchingIgnoresCase() {
        XCTAssertEqual(SettingsSearch.results(for: "FONT SIZE").flatMap(\.entries).map(\.title), ["Font size"])
    }

    func testSectionNameMatchesWithoutEntries() {
        let results = SettingsSearch.results(for: "Companio")
        let companion = results.first { $0.section == .companion }
        XCTAssertNotNil(companion)
    }

    func testTitlePrefixMatchesRankFirst() {
        let titles = SettingsSearch.results(for: "font").first { $0.section == .terminal }?.entries.map(\.title)
        XCTAssertEqual(titles?.prefix(2), ["Font", "Font size"])
    }

    func testResultsFollowSidebarOrder() {
        let sections = SettingsSearch.results(for: "companion").map(\.section)
        XCTAssertEqual(sections, sections.sorted { $0.index < $1.index })
    }

    func testIndexIncludesEveryPermission() {
        let titles = Set(SettingsSearch.index.filter { $0.section == .permissions }.map(\.title))
        XCTAssertEqual(titles, Set(SystemPermission.allCases.filter { permission in
            SystemPermission.Group.allCases.contains { $0.permissions.contains(permission) }
        }.map(\.title)))
    }

    func testIndexEntriesHaveUniqueIDs() {
        let ids = SettingsSearch.index.map(\.id)
        XCTAssertEqual(ids.count, Set(ids).count)
    }

    func testCompanionResultsOpenThePageWithoutACard() {
        // Every Companion card depends on the relay state, so no result may wait for one.
        let companion = SettingsSearch.index.filter { $0.section == .companion }
        XCTAssertFalse(companion.isEmpty)
        XCTAssertTrue(companion.allSatisfy { $0.card == nil })
    }

    func testFindsDeploymentCredentials() {
        let results = SettingsSearch.results(for: "deployment")
        XCTAssertEqual(results.first?.section, .companion)
        XCTAssertEqual(results.first?.entries.map(\.title), ["Deployment credentials"])
    }

    func testConversationSettingsAreFoundInTheirOwnSection() {
        for query in ["use conversations", "agent for new conversations", "model", "reasoning",
                      "permissions", "setup script", "for skills in every agent", "reading width"] {
            XCTAssertTrue(SettingsSearch.results(for: query).contains { $0.section == .conversations }, query)
        }
        for query in ["new workspace opens", "new pane opens"] {
            XCTAssertEqual(SettingsSearch.results(for: query).map(\.section), [.general], query)
        }
    }

    func testGPURenderingSwitchesToGlobalScope() {
        let entry = SettingsSearch.results(for: "metal").flatMap(\.entries).first
        XCTAssertEqual(entry?.title, "GPU rendering (experimental)")
        XCTAssertEqual(entry?.isGlobalOnly, true)
        XCTAssertEqual(
            SettingsSearch.index.filter { $0.isGlobalOnly && $0.section == .terminal }.map(\.title),
            ["GPU rendering (experimental)"])
    }

    func testSidebarGroupsListEverySectionOnce() {
        XCTAssertEqual(SettingsSection.sidebarGroups.flatMap { $0 }, SettingsSection.allCases)
    }
}

final class SettingsHistoryTests: XCTestCase {
    func testStartsWithoutBackOrForward() {
        let history = SettingsHistory(.general)
        XCTAssertEqual(history.current, .general)
        XCTAssertFalse(history.canGoBack)
        XCTAssertFalse(history.canGoForward)
    }

    func testBackAndForwardWalkVisitedPages() {
        var history = SettingsHistory(.general)
        history.visit(.terminal)
        history.visit(.agents)

        history.goBack()
        XCTAssertEqual(history.current, .terminal)
        history.goBack()
        XCTAssertEqual(history.current, .general)
        XCTAssertFalse(history.canGoBack)

        history.goForward()
        XCTAssertEqual(history.current, .terminal)
        XCTAssertTrue(history.canGoForward)
    }

    func testVisitAfterGoingBackDropsForwardPages() {
        var history = SettingsHistory(.general)
        history.visit(.terminal)
        history.visit(.agents)
        history.goBack()
        history.visit(.browser)

        XCTAssertEqual(history.pages, [.general, .terminal, .browser])
        XCTAssertFalse(history.canGoForward)
    }

    func testVisitingTheCurrentPageAddsNothing() {
        var history = SettingsHistory(.general)
        history.visit(.general)
        XCTAssertEqual(history.pages, [.general])
    }
}
