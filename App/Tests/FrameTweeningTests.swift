import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class FrameTweeningTests: XCTestCase {
    private let photo = URL(fileURLWithPath: "/photo.png")
    private let clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 2))
    private let keys = [Keyframe(time: .zero, value: 0), Keyframe(time: Time(seconds: 1), value: 1)]

    private func check(_ layer: FrameLayer, _ expected: Bool, line: UInt = #line) {
        // The same layer inside two compounds must also drive the preview and export clock.
        let inner = FrameLayer(source: .nested([layer]), clip: clip)
        let outer = FrameLayer(source: .nested([inner]), clip: clip)
        for finalQuality in [false, true] {
            for root in [layer, outer] {
                let instruction = FrameInstruction(timeRange: clip.range.cm, layers: [root], frame: FrameRate.fps30.frame,
                                                   filler: 1, finalQuality: finalQuality)
                XCTAssertEqual(instruction.containsTweening, expected, line: line)
            }
        }
    }

    func testOnlyTimeVaryingPicturePropertiesRequireRepeatedRenders() {
        var layer = FrameLayer(source: .still(photo), clip: clip)
        layer.clip.keyframes.volume = keys
        layer.clip.keyframes.scale = [keys[0]]
        check(layer, false)
        for property in ClipProperty.allCases where property != .volume {
            layer.clip.keyframes[property] = keys
            check(layer, true)
            layer.clip.keyframes[property] = []
        }
        layer.clip.fadeOut = Time(seconds: 1)
        check(layer, true)
        layer.clip.fadeOut = .zero
        layer.transition = .init(kind: .crossDissolve, role: .incoming, window: clip.range)
        check(layer, true)
    }

    func testMasksCropsAndProceduralMotionRespectEffectSwitch() {
        var layer = FrameLayer(source: .still(photo), clip: clip)
        layer.clip.masks = [Mask(shape: .rectangle)]
        check(layer, false)
        layer.clip.masks[0].centerX.keyframes = keys
        check(layer, true)
        layer.clip.masks = []
        layer.clip.effects = [Effect(kind: .crop)]
        check(layer, false)
        layer.clip.effects[0].parameters["left"]?.keyframes = keys
        check(layer, true)
        layer.clip.effects[0].enabled = false
        check(layer, false)
        layer.clip.effects.append(Effect(kind: .cameraShake))
        check(layer, true)
        layer.clip.effects[1].enabled = false
        check(layer, false)
    }

    func testGeneratedPicturesAdvanceOnRepeatedFillerBuffers() {
        var title = TitleContent()
        check(FrameLayer(source: .title(title), clip: clip), false)
        title.animation.inStyle = .fade
        check(FrameLayer(source: .title(title), clip: clip), true)
        var graphic = GraphicContent(shapes: [GraphicShape(kind: .rectangle)])
        check(FrameLayer(source: .graphic(graphic, nil), clip: clip), false)
        graphic.shapes[0].revealFollowsClip = true
        check(FrameLayer(source: .graphic(graphic, nil), clip: clip), true)
        let animation = StillAnimation(frameDurations: [Time(seconds: 0.1), Time(seconds: 0.2)])
        check(FrameLayer(source: .animated(photo, animation), clip: clip), true)
    }
}
