import EditorCore
import XCTest
@testable import Editor

final class RadiantGlowPlanTests: XCTestCase {
    let wide = CGSize(width: 1920, height: 1080)

    func testDefaultMatchesTheSharedHalvingsAndKeepsTotalLight() {
        let plan = RadiantGlowPlan(Effect(kind: .radiantGlow), at: .zero, pixels: wide, pixelScale: 1)
        XCTAssertEqual(plan.levels.map(\.size), [CGSize(width: 960, height: 540), CGSize(width: 480, height: 270),
            CGSize(width: 240, height: 135), CGSize(width: 120, height: 67), CGSize(width: 60, height: 33),
            CGSize(width: 30, height: 16), CGSize(width: 15, height: 8)])
        XCTAssertEqual(plan.levels.first?.weight ?? 0, 64.0 / 127, accuracy: 1e-8)
        XCTAssertEqual(plan.levels.last?.weight ?? 0, 1.0 / 127, accuracy: 1e-8)
        XCTAssertEqual(plan.knee, 0.15, accuracy: 1e-8)
        XCTAssertEqual(plan.tint, [1, 0.5, 0])
    }

    func testQualityCountsOnlyTheWidestLevelsAndDoesNotChangeTheRadius() {
        var e = Effect(kind: .radiantGlow)
        e.parameters["radius"] = Animatable(value: 1000)
        for width in [2, 3, 5, 683, 1024, 1920, 3840, 7680] {
            let size = CGSize(width: width, height: width * 9 / 16)
            for falloff: Double in [0, 0.25, 1] {
                e.parameters["falloff"] = Animatable(value: falloff)
                for quality in 4...12 {
                    e.parameters["quality"] = Animatable(value: Double(quality))
                    let plan = RadiantGlowPlan(e, at: .zero, pixels: size, pixelScale: size.height / 1080)
                    XCTAssertEqual(plan.levels.filter { $0.weight > 0 }.count, min(plan.levels.count, quality))
                    XCTAssertEqual(plan.levels.reduce(0) { $0 + $1.weight }, 1, accuracy: 1e-8)
                    if width == 1920 { XCTAssertEqual(plan.levels.count, 9) }
                    for level in plan.levels {
                        XCTAssertGreaterThanOrEqual(min(level.size.width, level.size.height), 1)
                    }
                    if width >= 683 {
                        let pixels = plan.levels.reduce(CGFloat.zero) { $0 + $1.size.width * $1.size.height }
                        XCTAssertLessThanOrEqual(pixels, size.width * size.height / 3)
                    }
                }
            }
        }
    }

    func testKeyedSourceClockPixelScaleAndHalfwaySwitches() {
        var e = Effect(kind: .radiantGlow)
        func ramp(_ first: Double, _ last: Double) -> Animatable {
            Animatable(value: 0, keyframes: [Keyframe(time: .zero, value: first),
                                              Keyframe(time: Time(seconds: 2), value: last)])
        }
        e.parameters["radius"] = ramp(32, 96)
        e.parameters["exposure"] = ramp(-2, 4)
        for key in ["luminanceOnly", "blend", "glowOnly"] { e.parameters[key] = ramp(0, 1) }
        let start = RadiantGlowPlan(e, at: .zero, pixels: wide, pixelScale: 0.5)
        let middle = RadiantGlowPlan(e, at: Time(seconds: 1), pixels: wide, pixelScale: 0.5)
        XCTAssertEqual(start.levels.count, 4)
        XCTAssertEqual(middle.levels.count, 5)
        XCTAssertEqual(start.gain, 0.25)
        XCTAssertEqual(middle.gain, 2, accuracy: 0.0001)
        XCTAssertFalse(start.luminanceOnly || start.screen || start.glowOnly)
        XCTAssertTrue(middle.luminanceOnly && middle.screen && middle.glowOnly)
    }

    func testOddTilesCoverAllRedAndBlueLookupsAtTheCorners() {
        for width in [13, 135, 1921, 7679] {
            let output = CGSize(width: width, height: width * 2 - 1)
            let input = CGSize(width: width / 2, height: width - 1)
            let map = GlowSampling(from: input, to: output, support: 0, chromatic: 1)
            for x in [CGFloat.zero, output.width - 1] {
                for y in [CGFloat.zero, output.height - 1] {
                    let region = map.region(for: CGRect(x: x, y: y, width: 1, height: 1))
                    for factor: CGFloat in [0.95, 1, 1.05] {
                        let px = ((x + 0.5) * map.x - input.width / 2) * factor + input.width / 2
                        let py = ((y + 0.5) * map.y - input.height / 2) * factor + input.height / 2
                        XCTAssertTrue(region.contains(CGRect(x: px - 0.5, y: py - 0.5, width: 1, height: 1)))
                    }
                }
            }
        }
    }
}
