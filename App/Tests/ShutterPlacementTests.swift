import EditorCore
import Foundation
import XCTest
@testable import Editor

final class ShutterPlacementTests: XCTestCase {
    private func path(count: Int = 64) -> Clip {
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 4), duration: Time(seconds: 2),
                        sourceStart: Time(seconds: 0.25))
        clip.keyframes.motionPath = MotionPathSettings(aspect: 9.0 / 16)
        let curve = KeyframeTemporal(incoming: .bezier, outgoing: .bezier,
                                     inHandle: TemporalHandle(speed: 0.3), outHandle: TemporalHandle(speed: 0.2))
        let tangents = SpatialTangents(inX: -0.28, inY: 0.09, outX: 0.16, outY: -0.01)
        for i in 0..<count {
            let time = Time(seconds: Double(i) / 24)
            let timing = i % 5 == 2 ? KeyframeTemporal(outgoing: .hold) : curve
            clip.keyframes.x.append(Keyframe(time: time, value: sin(Double(i)), temporal: timing, spatial: tangents))
            clip.keyframes.y.append(Keyframe(time: time, value: cos(Double(i))))
        }
        clip.keyframes.rotation = [Keyframe(time: .zero, value: -75), Keyframe(time: clip.duration, value: 30)]
        clip.keyframes.scale = [Keyframe(time: .zero, value: 0.4, easing: .easeInOut),
                                Keyframe(time: clip.duration, value: 2.3)]
        return clip
    }

    private func check(_ clip: Clip, at center: Time, open: Time, line: UInt = #line) {
        let start = center - open.scaled(by: 0.5)
        let shutter = ShutterPlacement(clip, from: start, to: start + open)
        for i in 0...32 {
            let time = start + open.scaled(by: Double(i) / 32)
            XCTAssertEqual(shutter.transform(at: time), clip.transform(at: time), "Sample \(i)", line: line)
        }
    }

    func testPositionMatchesCoreAcrossRetimeReverseAndTransitionHandles() {
        var clip = path()
        for ramp in [false, true] {
            if ramp {
                clip.speedRamp = [SpeedKey(time: Time(seconds: -0.2), speed: 0.5, easing: .hold),
                                  SpeedKey(time: Time(seconds: 0.4), speed: 2, easing: .easeOut),
                                  SpeedKey(time: clip.duration, speed: 0.2)]
            }
            for reverse in [false, true] {
                clip.reversed = reverse
                for t in [-0.5, 0, 0.25, 0.4, 1, 2, 2.5] {
                    check(clip, at: clip.start + Time(seconds: t), open: Time(flicks: 5_885_881))
                }
            }
        }
        clip.freeze = true
        check(clip, at: clip.start, open: FrameRate(60).frame)
    }

    func testLongPathUsesOnlyBracketingKeysAndIncludesCrossedKnots() {
        let keys = path(count: 3600).keyframes
        XCTAssertEqual(ShutterPlacement.keyRange(keys, covering: Time(seconds: 2.01)...Time(seconds: 2.02)), 48...49)
        XCTAssertEqual(ShutterPlacement.keyRange(keys, covering: Time(seconds: 2)...Time(seconds: 2.125)), 47...52)
        XCTAssertEqual(ShutterPlacement.keyRange(keys, covering: Time(seconds: -2)...Time(seconds: -1)), 0...1)
        XCTAssertEqual(ShutterPlacement.keyRange(keys, covering: Time(seconds: 160)...Time(seconds: 161)), 3598...3599)
    }

    func testUnpairedDuplicateAndNonMonotoneKeysKeepCoreFallback() {
        var clip = path()
        clip.keyframes.y[61].time += Time(flicks: 1)
        let range = Time.zero...Time(seconds: 1)
        XCTAssertNil(ShutterPlacement.keyRange(clip.keyframes, covering: range))
        check(clip, at: clip.start, open: FrameRate(120).frame)
        clip.keyframes.x[61].time = clip.keyframes.x[60].time
        clip.keyframes.y[61].time = clip.keyframes.x[61].time
        XCTAssertNil(ShutterPlacement.keyRange(clip.keyframes, covering: range))
        check(clip, at: clip.start, open: FrameRate(60).frame)
        clip = path()
        // A bad ramp can put intermediate samples outside the two endpoints.
        clip.speedRamp = [SpeedKey(time: .zero, speed: 2, easing: .hold),
                          SpeedKey(time: Time(seconds: 0.5), speed: -2)]
        check(clip, at: clip.start + Time(seconds: 0.5), open: Time(seconds: 1))
    }
}
