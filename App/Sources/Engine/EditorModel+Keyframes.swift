import EditorCore
import Foundation

// Keyframe easing for the screens: change how a value goes on from its keyframe at a timeline time, keeping the
// keyframe's value. Each call is one undo step named "Keyframe easing" (none when nothing changed, e.g. no keyframe
// at that time). False if the edit isn't possible (a locked track, a clip, mask or effect that is gone).
// Curves: `Easing.presets` plus a custom `Easing(controlPoints:)`; see docs/effects-and-keyframes.md.
extension EditorModel {
    /// A clip setting's keyframe (opacity, volume, scale, position, rotation).
    @discardableResult
    func setKeyframeEasing(_ easing: Easing, _ property: ClipProperty, of clipID: UUID, at time: Time) -> Bool {
        edit("Keyframe easing") { try $0.setKeyframeEasing(easing, property, of: clipID, at: time) }
    }

    /// A mask number's keyframe.
    @discardableResult
    func setMaskKeyframeEasing(_ easing: Easing, _ parameter: MaskParameter, of maskID: UUID, in clipID: UUID,
                               at time: Time) -> Bool {
        edit("Keyframe easing") { try $0.setMaskKeyframeEasing(easing, parameter, of: maskID, in: clipID, at: time) }
    }

    /// An effect setting's keyframe.
    @discardableResult
    func setEffectKeyframeEasing(_ easing: Easing, parameter key: String, of effectID: UUID, in clipID: UUID,
                                 at time: Time) -> Bool {
        edit("Keyframe easing") {
            try $0.setEffectKeyframeEasing(easing, parameter: key, of: effectID, in: clipID, at: time)
        }
    }

    /// An audio effect setting's keyframe.
    @discardableResult
    func setAudioEffectKeyframeEasing(_ easing: Easing, parameter key: String, of effectID: UUID, in clipID: UUID,
                                      at time: Time) -> Bool {
        edit("Keyframe easing") {
            try $0.setAudioEffectKeyframeEasing(easing, parameter: key, of: effectID, in: clipID, at: time)
        }
    }
}
