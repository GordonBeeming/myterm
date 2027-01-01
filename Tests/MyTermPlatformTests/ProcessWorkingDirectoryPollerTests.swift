import Darwin
import XCTest
@testable import MyTermPlatform

final class ProcessWorkingDirectoryPollerTests: XCTestCase {
    func testProcessProviderReadsCurrentWorkingDirectory() {
        let provider = MacOSProcessWorkingDirectoryProvider()

        let actualDirectory = provider.workingDirectory(for: getpid())
        let expectedDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .standardizedFileURL

        XCTAssertEqual(
            TerminalWorkingDirectoryNormalizer.normalize(actualDirectory),
            expectedDirectory
        )
    }

    func testProcessProviderRejectsInvalidProcessID() {
        XCTAssertNil(MacOSProcessWorkingDirectoryProvider().workingDirectory(for: -1))
    }
}
