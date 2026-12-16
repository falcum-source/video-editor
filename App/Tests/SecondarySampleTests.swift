import EditorCore
import XCTest
@testable import Editor

final class SecondarySampleTests: XCTestCase {
    func testSampleBeforeMaskAndAnimatedFinishingSteps() {
        var color = ColorAdjustment()
        var key = HSLSecondary()
        key.showMask = true
        key.maskPreview = .whiteOnBlack
        color.grade.secondary = key
        for p in [ColorParameter.exposure, .shadows, .vibrance, .sharpen, .vignetteAmount] {
            color.keyframes[p] = [Keyframe(time: .zero, value: 0), Keyframe(time: Time(flicks: 8), value: 0.4)]
        }
        let input = SecondarySample.input(color, at: Time(flicks: 8))
        XCTAssertTrue(input.keyframes.isEmpty)
        XCTAssertEqual(input.exposure, 0.4)
        XCTAssertEqual(input.grade.tone.shadows, 0.4)
        XCTAssertEqual(input.grade.creative.vibrance, 0.4)
        XCTAssertNil(input.grade.secondary)
        XCTAssertEqual(input.grade.creative.sharpen, 0)
        XCTAssertEqual(input.grade.vignette, .none)
    }

    func testSamplingThirdCorrectionUsesOnlyEarlierCorrectionsWithoutMasks() {
        var first = HSLSecondary()
        first.hueRange = 180
        first.hueShift = 75
        first.blur = 0.2
        first.showMask = true
        var second = HSLSecondary()
        second.saturation = 0.4
        second.hueRange = 180
        second.showMask = true
        second.maskPreview = .whiteOnBlack
        var later = HSLSecondary()
        later.brightness = 0.5
        var color = ColorAdjustment()
        color.grade.secondaries = [first, second, later, later]
        let sample = SecondarySample.input(color, at: .zero, before: 2)
        first.showMask = false
        second.showMask = false
        XCTAssertEqual(sample.grade.secondaries, [first, second])
        let red = SIMD3<Double>(1, 0, 0)
        XCTAssertEqual(sample.grade.applyAfterLook(red), second.apply(first.apply(red)))
        XCTAssertTrue(color.grade.secondaries[0].showMask)
        XCTAssertTrue(color.grade.secondaries[1].showMask)
        XCTAssertTrue(SecondarySample.input(color, at: .zero, before: 0).grade.secondaries.isEmpty)
        color.grade.off = [.secondary]
        XCTAssertTrue(SecondarySample.input(color, at: .zero, before: 2).grade.active.secondaries.isEmpty)
    }

    func testPickUpdatesOnlyTargetAndNeverRecreatesRemovedSlot() throws {
        var key = HSLSecondary()
        key.showMask = true
        key.contrast = 0.25
        let stack = ColorGrade(secondaries: [HSLSecondary(), key, HSLSecondary()])
        let frame = FramePixels(width: 1, height: 1, bytes: [0, 255, 0, 255])
        func pick(_ index: Int, in grade: ColorGrade) -> ColorGrade? {
            SecondarySample.pickedGrade(grade, index: index, in: frame, along: [SIMD2(0.5, 0.5)])
        }
        let result = try XCTUnwrap(pick(1, in: stack))
        XCTAssertEqual(result.secondaries.count, 3)
        XCTAssertEqual(result.secondaries[0], stack.secondaries[0])
        XCTAssertEqual(result.secondaries[1].hue, 120, accuracy: 0.001)
        XCTAssertEqual(result.secondaries[1].contrast, 0.25)
        XCTAssertTrue(result.secondaries[1].showMask)
        XCTAssertEqual(result.secondaries[2], stack.secondaries[2])
        XCTAssertNil(pick(3, in: stack))
        XCTAssertNil(pick(-1, in: stack))
        XCTAssertNil(pick(1, in: .identity))
        XCTAssertEqual(pick(0, in: .identity)?.secondaries.count, 1)
    }

    func testTapUsesVisibleRowsAndPreservesCorrections() throws {
        var key = HSLSecondary()
        key.temperature = 0.2
        key.invert = true
        key.showMask = true
        key.maskPreview = .colorOnBlack
        let row: [UInt8] = [0, 0, 128, 128, 0, 0, 0, 0, 0, 255, 0, 255]
        let blue: [UInt8] = [255, 0, 0, 255, 255, 0, 0, 255, 0, 255, 0, 255]
        let frame = FramePixels(width: 2, height: 4, bytesPerRow: 12, layout: .bgra, bytes: row + row + blue + blue)
        let first = try XCTUnwrap(SecondarySample.pick(key, in: frame, along: [SIMD2(0, 0)]))
        XCTAssertEqual(first.hue, 0, accuracy: 0.001)
        XCTAssertEqual(first.lumaHigh, 0.2126 + 0.05, accuracy: 0.001)
        XCTAssertEqual(first.saturationLow, 0.95, accuracy: 0.001)
        XCTAssertEqual(first.temperature, 0.2)
        XCTAssertTrue(first.invert)
        XCTAssertTrue(first.showMask)
        XCTAssertEqual(first.maskPreview, .colorOnBlack)
        let last = try XCTUnwrap(SecondarySample.pick(key, in: frame, along: [SIMD2(1, 1)]))
        XCTAssertEqual(last.hue, 240, accuracy: 0.001)
    }

    func testStrokeAccumulatesDistinctColoursWithoutWeightingRepeatedTaps() throws {
        let red: [UInt8] = [255, 0, 0, 255]
        let green: [UInt8] = [0, 255, 0, 255]
        let frame = FramePixels(width: 4, height: 1, bytes: red + red + green + green)
        let path: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(0, 0), SIMD2(1, 0)]
        let key = try XCTUnwrap(SecondarySample.pick(HSLSecondary(), in: frame, along: path))
        XCTAssertEqual(key.hue, 60, accuracy: 0.001)
        XCTAssertEqual(key.hueRange, 65, accuracy: 0.001)
    }

    func testRejectsEmptyPatchAndInvalidTap() throws {
        let key = HSLSecondary()
        var frame = FramePixels(width: 1, height: 1, bytes: [0, 0, 0, 0])
        XCTAssertNil(SecondarySample.pick(key, in: frame, along: [SIMD2(0.5, 0.5)]))
        frame.bytes = [0, 255, 0, 255]
        XCTAssertNil(SecondarySample.pick(key, in: frame, along: [SIMD2(.nan, 0)]))
        XCTAssertNil(SecondarySample.pick(key, in: frame, along: [SIMD2(1.1, 0)]))
        let green = try XCTUnwrap(SecondarySample.pick(key, in: frame, along: [SIMD2(0.5, 0.5)]))
        XCTAssertEqual(green.hue, 120, accuracy: 0.001)
    }
}
