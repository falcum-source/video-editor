import EditorCore
import Foundation
import XCTest
@testable import Editor

final class SubjectMaskInputTests: XCTestCase {
    func testBlurRadiusDependsOnFitButUntouchedInputIgnoresPlacement() {
        let portrait = CGRect(x: 0, y: 0, width: 1080, height: 1920)
        let size = CGSize(width: 1920, height: 1080)
        let fit = Compositor.pixelScale(portrait, in: size, .fit)
        let fill = Compositor.pixelScale(portrait, in: size, .fill)
        XCTAssertNotEqual(fit, fill)
        let mask = Effect(kind: .removeBackground)
        let blur = Effect(kind: .gaussianBlur)
        func key(_ effects: [Effect], _ scale: CGFloat, redacted: Bool = false) -> Int {
            let plan = SubjectMaskInputs(source: 1, effects: effects, redacted: redacted)
            return plan.key(at: effects.count - 1, picture: 1, pixelScale: scale, motionScale: nil)
        }
        XCTAssertNotEqual(key([blur, mask], fit), key([blur, mask], fill))
        XCTAssertNotEqual(key([mask], fit, redacted: true), key([mask], fill, redacted: true))
        XCTAssertEqual(key([mask], fit), key([mask], fill))
    }

    func testFlowChangesWithSpeedFrameRateAndHoldOnlyWhenBeforeMask() {
        let plan = SubjectMaskInputs(source: 1, effects: [Effect(kind: .removeBackground), Effect(kind: .motionBlur),
                                                         Effect(kind: .removeBackground)])
        func key(_ index: Int, _ scale: CGFloat?, picture: Int = 1) -> Int {
            plan.key(at: index, picture: picture, pixelScale: 1, motionScale: scale)
        }
        XCTAssertEqual(key(0, 2), key(0, 4))
        XCTAssertNotEqual(key(2, 2), key(2, 4))
        XCTAssertNotEqual(key(2, 2), key(2, nil))
        XCTAssertNotEqual(key(2, 2), key(2, 2, picture: 3))
        XCTAssertEqual(key(2, 2, picture: 0), 0)
        XCTAssertEqual(key(1, 2), 0)
    }

    func testOnlyActiveEffectsBeforeEachMaskInvalidateItsInput() {
        var stack = [Effect(kind: .gaussianBlur), Effect(kind: .removeBackground), Effect(kind: .removeBackground)]
        stack[0].parameters["radius"]?.keyframes = (0..<1800).map {
            Keyframe(time: FrameRate.fps60.time(ofFrame: Int64($0)), value: Double($0 % 25))
        }
        func keys() -> [Int] {
            let plan = SubjectMaskInputs(source: 1, effects: stack)
            return [1, 2].map { plan.key(at: $0, picture: 1, pixelScale: 1, motionScale: nil) }
        }
        let original = keys()
        stack.append(Effect(kind: .glow))
        XCTAssertEqual(keys(), original)
        stack[1].parameters["blur"]?.value = 7
        let changed = keys()
        XCTAssertEqual(original[0], changed[0])
        XCTAssertNotEqual(original[1], changed[1])
        stack[0].parameters["radius"]?.keyframes[1799].value = 88
        XCTAssertNotEqual(keys()[0], changed[0])
        stack[0].enabled = false
        let disabled = keys()
        stack[0].parameters["radius"]?.keyframes.removeAll()
        XCTAssertEqual(keys(), disabled)
    }

    func testInterpolationTimingFreezeAndPreparedReverseAreDistinct() {
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 4))
        clip.slowMotionQuality = .frameBlending
        clip.speed = 0.5
        let url = URL(fileURLWithPath: "/video.mov")
        func key(_ reverse: UUID? = nil) -> Int {
            Compositor.pictureKey(clip, url: url, reverseLoad: reverse, pipeline: .sdr)
        }
        let slow = key()
        clip.speed = 1
        XCTAssertNotEqual(key(), slow)
        clip.speed = 0.5
        clip.speedRamp = [SpeedKey(time: .zero, speed: 0.5), SpeedKey(time: clip.duration, speed: 1)]
        XCTAssertNotEqual(key(), slow)
        clip.speedRamp = nil
        clip.freeze = true
        XCTAssertNotEqual(key(), slow)
        clip.freeze = false
        clip.reversed = true
        let prepared = UUID()
        XCTAssertNotEqual(key(), key(prepared))
        XCTAssertEqual(key(prepared), key(prepared))
        XCTAssertNotEqual(key(prepared), key(UUID()))
    }
}
