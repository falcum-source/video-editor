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
