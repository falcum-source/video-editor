import EditorCore
import XCTest
@testable import Editor

final class SubjectMaskPlanTests: XCTestCase {
    func testInvisibleBlurDoesNotRequestSegmentation() throws {
        var effect = Effect(kind: .removeBackground)
        effect.parameters["background"]?.value = 1
        effect.parameters["blur"]?.value = 0
        XCTAssertNil(SubjectMaskPlan(effect, at: .zero, scale: 1, unchangedPhoto: false))
        effect.parameters["blur"]?.value = 1
        XCTAssertNil(SubjectMaskPlan(effect, at: .zero, scale: 0.25, unchangedPhoto: false))
        XCTAssertNotNil(SubjectMaskPlan(effect, at: .zero, scale: 0.3, unchangedPhoto: false))
        for background in [0.0, 2] {
            effect.parameters["background"]?.value = background
            let active = try XCTUnwrap(SubjectMaskPlan(effect, at: .zero, scale: 0.25, unchangedPhoto: false))
            XCTAssertEqual(active.background, Int(background))
        }
    }

    func testOnlyThePictureClockStopsOnAPhoto() throws {
        var effect = Effect(kind: .removeBackground)
        effect.parameters["background"]?.value = 1
        let keys = [Keyframe(time: .zero, value: 0), Keyframe(time: Time(seconds: 1), value: 1)]
        effect.parameters["subject"]?.keyframes = keys
        effect.parameters["blur"]?.keyframes = keys
        let early = try XCTUnwrap(SubjectMaskPlan(effect, at: Time(seconds: 0.4), scale: 1, unchangedPhoto: true))
        let late = try XCTUnwrap(SubjectMaskPlan(effect, at: Time(seconds: 1), scale: 1, unchangedPhoto: true))
        XCTAssertFalse(early.anySubject)
        XCTAssertTrue(late.anySubject)
        XCTAssertGreaterThan(late.blur, early.blur)
        XCTAssertEqual(early.pictureTime, late.pictureTime)
        let at = Time(seconds: 1)
        let video = try XCTUnwrap(SubjectMaskPlan(effect, at: at, scale: 1, unchangedPhoto: false))
        XCTAssertEqual(video.pictureTime, at)
    }
}
