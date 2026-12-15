import EditorCore
import XCTest
@testable import Editor

final class TimelineTickWindowTests: XCTestCase {
    func testScrollAndReplay() {
        let scale = TimelineScale(rate: .fps60, duration: Time(seconds: 57))
        let width: CGFloat = 1194
        var window: TimelineTickWindow?
        var draws = 0
        for frame in 0..<3400 {
            let left = scale.x(scale.rate.time(ofFrame: Int64(frame))) - width / 2
            if window?.covers(scale: scale, left: left, width: width) != true {
                window = TimelineTickWindow(scale: scale, left: left, width: width)
                draws += 1
            }
            XCTAssertLessThanOrEqual(window!.origin, left)
            XCTAssertGreaterThanOrEqual(window!.origin + window!.width, left + width)
        }
        XCTAssertEqual(draws, 16)
        XCTAssertFalse(window!.covers(scale: scale, left: -width / 2, width: width))
    }

    func testInvalidatesOnZoomResizeRateAndDuration() {
        var scale = TimelineScale(rate: .fps30, duration: Time(seconds: 33))
        let window = TimelineTickWindow(scale: scale, left: -90, width: 400)
        XCTAssertTrue(window.covers(scale: scale, left: -180, width: 400))
        XCTAssertFalse(window.covers(scale: scale, left: -90, width: 401))
        scale.rate = .fps60
        XCTAssertFalse(window.covers(scale: scale, left: -90, width: 400))
        scale.rate = .fps30
        scale.duration = Time(seconds: 36)
        XCTAssertFalse(window.covers(scale: scale, left: -90, width: 400))
        scale.duration = Time(seconds: 33)
        scale.zoom(from: 72, by: 2)
        XCTAssertFalse(window.covers(scale: scale, left: -90, width: 400))
    }
}
