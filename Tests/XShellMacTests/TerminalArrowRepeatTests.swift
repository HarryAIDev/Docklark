import XCTest
@testable import XShellMac

final class TerminalArrowRepeatTests: XCTestCase {
    func testFirstSecondFractionalGrowthAndBoundedSpeed() {
        var repeatState = TerminalArrowRepeat()
        XCTAssertEqual(repeatState.count(keyCode: 123, timestamp: 10, isRepeat: false), 1)
        for time in [10.3, 10.9, 11] {
            XCTAssertEqual(repeatState.count(keyCode: 123, timestamp: time, isRepeat: true), 1)
        }
        XCTAssertEqual(repeatState.count(keyCode: 123, timestamp: 11.5, isRepeat: true), 1)
        XCTAssertEqual(repeatState.count(keyCode: 123, timestamp: 11.5, isRepeat: true), 2)
        for seconds in [2, 3, 5, 12, 30] {
            XCTAssertEqual(repeatState.count(keyCode: 123, timestamp: 10 + Double(seconds), isRepeat: true), min(seconds, TerminalArrowRepeat.maximumMultiplier))
        }
        // A delivery gap samples the current multiplier, never integrates missed repeats.
        XCTAssertEqual(repeatState.count(keyCode: 123, timestamp: 110, isRepeat: true), TerminalArrowRepeat.maximumMultiplier)
    }

    func testDirectionFreshPressResetAndInvalidClockDiscardAccumulation() {
        var repeatState = TerminalArrowRepeat()
        _ = repeatState.count(keyCode: 123, timestamp: 0, isRepeat: false)
        XCTAssertEqual(repeatState.count(keyCode: 123, timestamp: 5, isRepeat: true), 5)
        XCTAssertEqual(repeatState.count(keyCode: 124, timestamp: 6, isRepeat: false), 1)
        XCTAssertEqual(repeatState.count(keyCode: 124, timestamp: 10, isRepeat: false), 1)
        _ = repeatState.count(keyCode: 124, timestamp: 11.5, isRepeat: true)
        repeatState.reset()
        XCTAssertEqual(repeatState.count(keyCode: 124, timestamp: 12, isRepeat: true), 1)
        XCTAssertEqual(repeatState.count(keyCode: 124, timestamp: .nan, isRepeat: true), 1)
        XCTAssertEqual(repeatState.count(keyCode: 124, timestamp: 15, isRepeat: true), 1)
        XCTAssertEqual(repeatState.count(keyCode: 124, timestamp: 14, isRepeat: true), 1)
    }
}
