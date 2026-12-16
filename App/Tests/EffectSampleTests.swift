import EditorCore
import XCTest
@testable import Editor

final class EffectSampleTests: XCTestCase {
    func testEveryRangeMatchesCoreForMissingInvalidAndOvershootingValues() {
        let end = Time(seconds: 1)
        let times = [Time.zero, end, Time(seconds: -1), Time(seconds: 0.3), Time(seconds: 0.2)]
        for kind in EffectKind.allCases {
            let effect = Effect(kind: kind)
            for p in kind.parameters {
                var current = effect
                let low = p.range.lowerBound, high = p.range.upperBound
                for number: Double in [-.infinity, .infinity, .nan, -0.0, low - 1, high + 1, low, high] {
                    current.parameters[p.key]?.value = number
                    XCTAssertEqual(EffectSample(current, at: .zero)(p.key), current.value(p.key, at: .zero))
                }
                current.parameters[p.key] = nil
                XCTAssertEqual(EffectSample(current, at: .zero)(p.key), current.value(p.key, at: .zero))
                current.parameters[p.key] = Animatable(value: 0, keyframes: [
                    Keyframe(time: .zero, value: low, easing: .cubicBezier(x1: 0.2, y1: 2, x2: 0.5, y2: 2)),
                    Keyframe(time: end, value: high)
                ])
                for t in times {
                    XCTAssertEqual(EffectSample(current, at: t)(p.key), current.value(p.key, at: t))
                }
            }
            XCTAssertEqual(EffectSample(effect, at: .zero)("unknown"), 0)
        }
    }

    func testReusingAnEffectIDCannotReuseAnotherFrameOrPriorEdit() {
        let start = Time(seconds: 1)
        let end = Time(seconds: 2)
        var effect = Effect(kind: .zoomPunch)
        effect.parameters["amount"]?.keyframes = [Keyframe(time: start, value: 0), Keyframe(time: end, value: 0.4)]
        let beforeEdit = EffectSample(effect, at: end)
        let preceding = end - Time(seconds: 1.0 / 60)
        XCTAssertNotEqual(beforeEdit("amount"), beforeEdit("amount", at: preceding))
        XCTAssertEqual(beforeEdit("amount", at: preceding), effect.value("amount", at: preceding))
        effect.parameters["amount"]?.keyframes[1].value = 0.2
        let afterEdit = EffectSample(effect, at: end)
        XCTAssertEqual(afterEdit("amount"), 0.2)
        XCTAssertEqual(beforeEdit("amount"), 0.4)
        XCTAssertEqual(afterEdit("amount", at: start), 0)
    }
}
