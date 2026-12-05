import Foundation
import XCTest
@testable import MyTermCore

final class LaunchdJobLoaderTests: XCTestCase {
    private final class Launchd {
        var commands: [String] = []
        var sleeps: [TimeInterval] = []
        var bootstrapOutputs: [LaunchdJobLoader.Output] = []
        /// Prints that still find the job, before launchd lets it go.
        var printsUntilGone = 0

        func run(_ arguments: [String]) -> LaunchdJobLoader.Output {
            commands.append(arguments[0])
            switch arguments[0] {
            case "print":
                if printsUntilGone > 0 {
                    printsUntilGone -= 1
                    return .init(status: 0, output: "service = {}")
                }
                return .init(status: 113, output: "Could not find service")
            case "bootstrap":
                return bootstrapOutputs.isEmpty ? .init(status: 0, output: "") : bootstrapOutputs.removeFirst()
            default:
                return .init(status: 0, output: "")
            }
        }

        func loader() -> LaunchdJobLoader {
            LaunchdJobLoader(run: { self.run($0) }, sleep: { self.sleeps.append($0) })
        }
    }

    private let eio = LaunchdJobLoader.Output(status: 5, output: "Bootstrap failed: 5: Input/output error")

    func testABootstrapThatHitsTheTeardownRaceTwiceIsRetriedUntilItLoads() throws {
        let launchd = Launchd()
        launchd.bootstrapOutputs = [eio, eio]
        try launchd.loader().bootstrap(domain: "gui/501", plist: "/p.plist", target: "gui/501/x", afterBootout: true)
        XCTAssertEqual(launchd.commands, ["print", "bootstrap", "bootstrap", "bootstrap"])
        XCTAssertEqual(launchd.sleeps, [0.25, 0.5])
    }

    func testAPersistentIOErrorThrowsAfterTheBoundedRetriesRatherThanFailingSilently() {
        let launchd = Launchd()
        launchd.bootstrapOutputs = Array(repeating: eio, count: 10)
        XCTAssertThrowsError(try launchd.loader().bootstrap(
            domain: "gui/501", plist: "/p.plist", target: "gui/501/x", afterBootout: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Input/output error"))
        }
        XCTAssertEqual(launchd.commands.filter { $0 == "bootstrap" }.count, 5)
        XCTAssertEqual(launchd.sleeps, [0.25, 0.5, 1, 2])
    }

    func testAnAlreadyBootstrappedAnswerIsRetriedToo() throws {
        let launchd = Launchd()
        launchd.bootstrapOutputs = [.init(status: 37, output: "Bootstrap failed: 37: Operation already in progress")]
        try launchd.loader().bootstrap(domain: "gui/501", plist: "/p.plist", target: "gui/501/x", afterBootout: true)
        XCTAssertEqual(launchd.commands.filter { $0 == "bootstrap" }.count, 2)
    }

    func testALaunchdThatWordsTheRaceAsOperationInProgressIsRetriedWhateverStatusWasKept() throws {
        let launchd = Launchd()
        launchd.bootstrapOutputs = [.init(status: 1, output: "Bootstrap failed: 37: Operation already in progress")]
        try launchd.loader().bootstrap(domain: "gui/501", plist: "/p.plist", target: "gui/501/x", afterBootout: true)
        XCTAssertEqual(launchd.commands.filter { $0 == "bootstrap" }.count, 2)
    }

    func testAnyOtherFailureIsNotRetried() {
        let launchd = Launchd()
        launchd.bootstrapOutputs = [.init(status: 1, output: "Path had bad ownership/permissions")]
        XCTAssertThrowsError(try launchd.loader().bootstrap(
            domain: "gui/501", plist: "/p.plist", target: "gui/501/x", afterBootout: false))
        XCTAssertEqual(launchd.commands, ["bootstrap"])
        XCTAssertEqual(launchd.sleeps, [])
    }

    func testItWaitsForTheBootedOutJobToDisappearBeforeBootstrapping() throws {
        let launchd = Launchd()
        launchd.printsUntilGone = 3
        try launchd.loader().bootstrap(domain: "gui/501", plist: "/p.plist", target: "gui/501/x", afterBootout: true)
        XCTAssertEqual(launchd.commands, ["print", "print", "print", "print", "bootstrap"])
        XCTAssertEqual(launchd.sleeps.count, 3)
    }

    func testAJobThatNeverDisappearsIsWaitedOnForAboutFiveSecondsThenBootstrapReportsWhy() {
        let launchd = Launchd()
        launchd.printsUntilGone = .max
        launchd.bootstrapOutputs = [.init(status: 1, output: "still loaded")]
        XCTAssertThrowsError(try launchd.loader().bootstrap(
            domain: "gui/501", plist: "/p.plist", target: "gui/501/x", afterBootout: true))
        XCTAssertEqual(launchd.commands.filter { $0 == "print" }.count, 50)
        XCTAssertEqual(launchd.sleeps.reduce(0, +), 5, accuracy: 0.001)
    }

    func testAJobThatWasNeverLoadedIsNotWaitedFor() throws {
        let launchd = Launchd()
        try launchd.loader().bootstrap(domain: "gui/501", plist: "/p.plist", target: "gui/501/x", afterBootout: false)
        XCTAssertEqual(launchd.commands, ["bootstrap"])
    }
}
