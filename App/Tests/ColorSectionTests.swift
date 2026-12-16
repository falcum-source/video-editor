import EditorCore
import XCTest
@testable import Editor

final class ColorSectionTests: XCTestCase {
    func testSectionResetKeepsOtherAnimationsAndBypass() {
        var color = ColorAdjustment(exposure: 0.5)
        color.grade.tone.shadows = 0.75
        color.grade.creative.vibrance = 0.3
        color.grade.off = [.vignette, .creative]
        let keys = [Keyframe(time: .zero, value: 0.25)]
        for p in ColorParameter.allCases { color.keyframes[p] = keys }
        color.clearGrade(.tone)
        XCTAssertEqual(color.grade.tone, .identity)
        XCTAssertEqual(color.grade.off, [.vignette, .creative])
        XCTAssertEqual(color.grade.creative.vibrance, 0.3)
        XCTAssertEqual(color.keyframes.count, 12)
        XCTAssertNil(color.keyframes[.shadows])
        XCTAssertEqual(color.keyframes[.vibrance], keys)
        XCTAssertEqual(color.keyframes[.vignetteFeather], keys)
        color.clearGrade()
        XCTAssertEqual(color.grade, .identity)
        XCTAssertEqual(color.exposure, 0.5)
        XCTAssertEqual(Set(color.keyframes.keys), [.exposure, .contrast, .saturation, .temperature, .tint])
        XCTAssertEqual(color.at(.zero).exposure, 0.25)
    }
}
