import EditorCore
import XCTest
@testable import Editor

final class SpeedRampDraftTests: XCTestCase {
    let rate = FrameRate.ntsc30

    func testFrameSnappingAndLocalPreview() {
        let clip = Clip(mediaID: UUID(), start: Time(seconds: 5), duration: rate.time(ofFrame: 60))
        var draft = SpeedRampDraft(clip: clip, rate: rate)
        XCTAssertTrue(draft.add(at: Time(seconds: 1)))
        XCTAssertEqual(draft.point.time, rate.time(ofFrame: 30))
        XCTAssertFalse(draft.add(at: Time(seconds: 1)))
        XCTAssertEqual(draft.keys.count, 3)
        draft.change(speed: 0.25)
        draft.shape(.hold)
        XCTAssertEqual(draft.curve.speed(atClipTime: rate.time(ofFrame: 45)), 0.25)
        XCTAssertNil(draft.clip.speedRamp)
        draft.move(to: .zero)
        XCTAssertEqual(draft.point.time, rate.frame)
        draft.move(to: clip.duration)
        XCTAssertEqual(draft.point.time, rate.time(ofFrame: 59))
    }

    func testSingleFrameAndBounds() {
        let clip = Clip(mediaID: UUID(), start: .zero, duration: rate.frame)
        var draft = SpeedRampDraft(clip: clip, rate: rate)
        XCTAssertFalse(draft.add(at: rate.frame.scaled(by: 0.5)))
        draft.change(speed: 99)
        XCTAssertEqual(draft.point.speed, Project.speedRange.upperBound)
        draft.change(speed: 0)
        XCTAssertEqual(draft.point.speed, Project.speedRange.lowerBound)
        draft.remove()
        draft.remove()
        XCTAssertEqual(draft.keys.count, 1)
        XCTAssertEqual(draft.index, 0)
    }

    func testTrimmedKeysOutsideTheClipArePreserved() {
        var clip = Clip(mediaID: UUID(), start: .zero, duration: rate.time(ofFrame: 30))
        clip.speedRamp = [SpeedKey(time: -rate.frame, speed: 2), SpeedKey(time: clip.duration + rate.frame, speed: 3)]
        var draft = SpeedRampDraft(clip: clip, rate: rate)
        XCTAssertTrue(draft.add(at: rate.time(ofFrame: 15)))
        XCTAssertEqual(draft.point.speed, 2.5, accuracy: 0.0001)
        draft.remove()
        XCTAssertEqual(draft.keys, clip.speedRamp)
    }
}
