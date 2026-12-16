import EditorCore
import XCTest
@testable import Editor

final class MixerKeyframeNavigationTests: XCTestCase {
    func testHiddenKeysAreReachableAfterExtendingTheTimelineAgain() {
        for rate in [FrameRate.ntsc24, .ntsc30, .fps60] {
            let frame = rate.time(ofFrame:)
            let keys = [0, 3, 10].map { Keyframe(time: frame($0), value: 1) }
            let atStart = MixerKeyframeNavigation(keys, at: .zero, rate: rate, duration: frame(3))
            XCTAssertNil(atStart.previous)
            XCTAssertEqual(atStart.current, keys[0])
            XCTAssertEqual(atStart.next, keys[1])
            XCTAssertTrue(atStart.beyondEnd)
            let shortened = MixerKeyframeNavigation(keys, at: frame(3), rate: rate, duration: frame(3))
            XCTAssertEqual(shortened.previous, keys[0])
            XCTAssertEqual(shortened.current, keys[1])
            XCTAssertNil(shortened.next)
            let extended = MixerKeyframeNavigation(keys, at: frame(4), rate: rate, duration: frame(10))
            XCTAssertEqual(extended.previous, keys[1])
            XCTAssertNil(extended.current)
            XCTAssertEqual(extended.next, keys[2])
            XCTAssertFalse(extended.beyondEnd)
        }
    }

    func testAdjacentFramesAndLongRecordedPass() {
        let rate = FrameRate.ntsc30
        let frame = rate.time(ofFrame:)
        let empty = MixerKeyframeNavigation([], at: .zero, rate: rate, duration: .zero)
        XCTAssertNil(empty.current)
        XCTAssertNil(empty.previous)
        XCTAssertNil(empty.next)
        XCTAssertFalse(empty.beyondEnd)
        let keys = (0..<10_000).map { Keyframe(time: frame(Int64($0)), value: Double($0)) }
        for i in [0, 1, 295, 4301, 9998, 9999] {
            let at = frame(Int64(i)) + Time(flicks: 1)
            let navigation = MixerKeyframeNavigation(keys, at: at, rate: rate, duration: frame(9_999))
            XCTAssertEqual(navigation.current, keys[i])
            XCTAssertEqual(navigation.previous, i == 0 ? nil : keys[i - 1])
            XCTAssertEqual(navigation.next, i == 9999 ? nil : keys[i + 1])
        }
    }
}
