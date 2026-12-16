import Foundation
import XCTest
@testable import Editor

final class MixerSliderFramesTests: XCTestCase {
    func testNarrowChannelGivesTheWholeRowToTheFader() {
        // A 320 pt sheet has 20 pt outside and 20 pt inside a channel.
        // The keyframe button consumes another 48 pt and a 2 pt gap.
        let phone = MixerSliderFrames(width: 320 - 40 - 50)
        XCTAssertEqual(phone.slider, CGRect(x: 0, y: 44, width: 230, height: 44))
        let grid = MixerSliderFrames(width: 294 - 20 - 50)
        XCTAssertEqual(grid.slider.width, 224)
        let roomy = MixerSliderFrames(width: 390 - 40 - 50)
        XCTAssertEqual(roomy.slider, CGRect(x: 60, y: 0, width: 164, height: 44))
    }

    func testSliderNeverLosesItsTouchAreaOrOverlapsReset() {
        for width in stride(from: CGFloat(68), through: 800, by: 0.5) {
            let frames = MixerSliderFrames(width: width)
            let controls = [frames.title, frames.slider, frames.reset]
            for (index, rect) in controls.enumerated() {
                XCTAssertGreaterThanOrEqual(rect.minX, 0)
                XCTAssertLessThanOrEqual(rect.maxX, width)
                XCTAssertEqual(rect.height, 44)
                for previous in controls.prefix(index) {
                    XCTAssertFalse(rect.insetBy(dx: 1, dy: 1).intersects(previous))
                }
            }
            XCTAssertGreaterThanOrEqual(frames.slider.width, min(100, width))
            XCTAssertEqual(frames.reset.maxX, width)
        }
    }
}
