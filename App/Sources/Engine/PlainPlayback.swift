import EditorCore
import Foundation

/// A single ordinary video layer. This only shortcuts repeated decisions:
/// decode, colour management, sizing, scopes and frame timing stay unchanged.
struct PlainPlayback: Equatable {
    let clipID: UUID
    let mediaID: UUID
    let track: Int32
    let orientation: UInt32
    let transform: ClipTransform
    let original: CGFloat
    let toneMapping: HDRToneMapping?

    init?(_ clip: Clip, track: Int32, orientation: UInt32, original: CGFloat) {
        guard clip.opacity == 1, clip.fadeIn == .zero, clip.fadeOut == .zero,
              !clip.effects.contains(where: \.enabled), clip.masks.isEmpty, clip.stabilization == nil,
              clip.blendMode == .normal, clip.color.isIdentity,
              clip.keyframes.opacity.isEmpty, clip.keyframes.rotation.isEmpty, clip.keyframes.scale.isEmpty,
              clip.keyframes.x.isEmpty, clip.keyframes.y.isEmpty, clip.keyframes.motionPath == nil,
              clip.transform.x == 0, clip.transform.y == 0, clip.transform.rotation == 0,
              clip.transform.scale == 1 else { return nil }
        self.clipID = clip.id
        self.mediaID = clip.mediaID
        self.track = track
        self.orientation = orientation
        self.transform = clip.transform
        self.original = original
        self.toneMapping = clip.toneMapping
    }

    /// A continuous source must be requested by *every* instruction. A
    /// caption can divide it into many instructions without creating a gap.
    static func covers(_ segments: [RenderSegment], duration: Time, video: UUID?) -> Bool {
        guard let video, duration > .zero else { return false }
        var cursor = Time.zero
        for segment in segments {
            guard segment.range.start == cursor, segment.range.duration > .zero,
                  segment.layers.contains(where: {
                      $0.clip.id == video && $0.transition == nil && $0.nested == nil && !$0.isAdjustment
                  }) else { return false }
            cursor = segment.range.end
        }
        return cursor == duration
    }
}
