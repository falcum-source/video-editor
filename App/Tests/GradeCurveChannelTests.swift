import EditorCore
import XCTest
@testable import Editor

final class GradeCurveChannelTests: XCTestCase {
    func testCurvesUseIndependentStorageAndNeutralDefaults() {
        var curves = ColorCurves()
        let edited = [CurvePoint(0, 1.3), CurvePoint(0.5, 0.4)]
        for channel in GradeCurveChannel.allCases {
            curves[keyPath: channel.path] = channel.defaults
            let colour = SIMD3<Double>(0.26, 0.55, 0.91)
            let result = curves.apply(colour)
            for i in 0..<3 { XCTAssertEqual(result[i], colour[i], accuracy: 1e-10) }
            curves[keyPath: channel.path] = []
        }
        for channel in [GradeCurveChannel.hueShift, .hueLuma, .lumaSat, .satSat] {
            curves[keyPath: channel.path] = edited
        }
        XCTAssertEqual(curves.hueVsHue.points, edited)
        XCTAssertEqual(curves.hueVsLuma.points, edited)
        XCTAssertEqual(curves.lumaVsSaturation.points, edited)
        XCTAssertEqual(curves.saturationVsSaturation.points, edited)
        curves[keyPath: GradeCurveChannel.hueShift.path] = []
        XCTAssertTrue(curves.hueVsHue.isIdentity)
        XCTAssertEqual(curves.hueVsLuma.points, edited)
        XCTAssertTrue(curves.hueVsSaturation.isIdentity)
    }

    func testShiftReadoutsAndLevelEndpoints() {
        for channel in [GradeCurveChannel.hueShift, .hueLuma, .lumaSat, .satSat] {
            XCTAssertEqual(channel.display(0), channel.range.lowerBound)
            XCTAssertEqual(channel.display(2), channel.range.upperBound)
            XCTAssertEqual(channel.display(1), channel.level ? 1 : 0)
            XCTAssertEqual(channel.stored(channel.display(1.34)), 1.34, accuracy: 1e-8)
            let points = [CurvePoint(0, 0.25), CurvePoint(0.5, 1.5)]
            let samples = channel.samples(points, segments: 96)
            XCTAssertEqual(samples.count, 97)
            XCTAssertEqual(samples.first, 0.25)
            XCTAssertEqual(samples.last, channel.level ? 1.5 : 0.25)
            XCTAssertEqual(samples[24], channel.value(points, at: 0.25), accuracy: 1e-8)
        }
    }
}
