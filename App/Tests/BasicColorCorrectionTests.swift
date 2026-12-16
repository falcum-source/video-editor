import EditorCore
import XCTest
@testable import Editor

final class BasicColorCorrectionTests: XCTestCase {
    func testBasicResetAndPresetsPreserveLookAndGradingAnimation() throws {
        var original = ColorAdjustment(exposure: 1, temperature: 0.6)
        original.grade.tone.shadows = 0.4
        original.grade.off = [.vignette]
        original.lut = LUTReference.builtIn(try XCTUnwrap(BuiltInLook.allCases.first))
        for p in ColorParameter.allCases {
            original.keyframes[p] = [Keyframe(time: .zero, value: 0.25)]
        }

        for preset in [ColorAdjustment.identity, ColorAdjustment(contrast: 1.12, saturation: 0)] {
            let updated = original.replacingBasic(with: preset)
            XCTAssertEqual(updated.lut, original.lut)
            XCTAssertEqual(updated.grade, original.grade)
            XCTAssertEqual(updated.keyframes.count, 11)
            for p in ColorParameter.allCases {
                if p.gradeSection == nil {
                    XCTAssertNil(updated.keyframes[p])
                    XCTAssertEqual(p.value(in: updated), p.value(in: preset))
                } else {
                    XCTAssertEqual(updated.keyframes[p], original.keyframes[p])
                }
            }
        }
    }
}
