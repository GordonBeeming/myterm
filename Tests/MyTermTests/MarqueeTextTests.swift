@testable import MyTermUI
import XCTest

final class MarqueeTextTests: XCTestCase {
    private func offset(_ elapsed: TimeInterval) -> CGFloat {
        MarqueeText.offset(elapsed: elapsed, textWidth: 268, gap: 32, pause: 1.5, pointsPerSecond: 30)
    }

    func testEachCycleStartsWithTheReadablePause() {
        XCTAssertEqual(offset(0), 0, "a new line starts at its beginning")
        XCTAssertEqual(offset(1.4), 0)
        XCTAssertEqual(offset(2.5), 30, accuracy: 0.001)
        // One cycle is the pause plus 300 points at 30 points a second.
        XCTAssertEqual(offset(11.5), 0, "the next cycle pauses again")
        XCTAssertEqual(offset(-5), 0, "a clock that steps back holds still")
    }
}
