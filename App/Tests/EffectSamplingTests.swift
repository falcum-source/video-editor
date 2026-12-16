import EditorCore
import XCTest
@testable import Editor

final class EffectSamplingTests: XCTestCase {
    func testOnlyBypassedStackKeepsThePlainPlaybackShortcut() throws {
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 1))
        func plain() -> PlainPlayback? { PlainPlayback(clip, track: 1, orientation: 1, original: 1) }
        let reference = try XCTUnwrap(plain())
        clip.effects = EffectKind.allCases.map { kind in
            var effect = Effect(kind: kind)
            effect.enabled = false
            return effect
        }
        for i in clip.effects.indices {
            XCTAssertEqual(plain(), reference)
            clip.effects[i].enabled = true
            XCTAssertNil(plain())
            clip.effects[i].enabled = false
        }
        clip.transform.x = 0.01
        XCTAssertNil(plain())
    }

    func testOnlyProvablyInactiveMotionChannelsSkipPreviousPicture() {
        let normal = Effect(kind: .motionBlur)
        var blur = normal
        blur.enabled = false
        XCTAssertFalse(MotionBlurSampling.needsPrevious([blur]))
        XCTAssertTrue(MotionBlurSampling.needsPrevious([blur, normal]))
        blur.enabled = true
        blur.parameters["shutterAngle"]?.value = 0
        XCTAssertFalse(MotionBlurSampling.needsPrevious([blur, normal]))
        let end = Time(seconds: 1)
        let zero = [Keyframe(time: .zero, value: 0), Keyframe(time: end, value: 0)]
        blur.parameters["shutterAngle"] = Animatable(value: 180, keyframes: zero)
        XCTAssertFalse(MotionBlurSampling.needsPrevious([blur]))
        blur.parameters["shutterAngle"]?.keyframes[1].value = 0.001
        XCTAssertTrue(MotionBlurSampling.needsPrevious([blur]))
        blur.parameters["shutterAngle"]?.keyframes = zero
        // A hand-edited tangent can open a shutter between two zero keys.
        blur.parameters["shutterAngle"]?.keyframes[0].temporal =
            KeyframeTemporal(outgoing: .bezier, outHandle: TemporalHandle(speed: 360))
        blur.parameters["shutterAngle"]?.keyframes[1].temporal = KeyframeTemporal()
        XCTAssertGreaterThan(blur.value("shutterAngle", at: Time(seconds: 0.5)), 0)
        XCTAssertTrue(MotionBlurSampling.needsPrevious([blur]))
        blur = normal
        blur.parameters["quality"]?.keyframes = [Keyframe(time: .zero, value: 1), Keyframe(time: end, value: 1)]
        XCTAssertFalse(MotionBlurSampling.needsPrevious([blur]))
        blur.parameters["quality"]?.keyframes[1].value = 1.5
        XCTAssertTrue(MotionBlurSampling.needsPrevious([blur]))
        blur.parameters.removeAll()
        XCTAssertTrue(MotionBlurSampling.needsPrevious([blur]))
    }
}
