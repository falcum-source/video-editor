import EditorCore
import Foundation

/// The outline and VoiceOver read the same evaluation of the selected
/// picture. A new playhead time alone needn't repaint a static transform.
struct MotionDisplay: Equatable {
    let transform: ClipTransform
    let projectWidth: Int
    let media: MediaItem

    init(clip: Clip, time: Time, media: MediaItem, projectWidth: Int) {
        self.transform = clip.transform(at: time)
        self.media = media
        self.projectWidth = projectWidth
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.transform == rhs.transform && lhs.projectWidth == rhs.projectWidth &&
            lhs.media.kind == rhs.media.kind && lhs.media.width == rhs.media.width && lhs.media.height == rhs.media.height
    }
}

// Use the same aspect fit and frame-relative position as the preview, including for portrait media.
struct MotionFrame {
    let center: CGPoint
    let corners: [CGPoint]

    init(size: CGSize, media: MediaItem, projectWidth: Int, transform t: ClipTransform) {
        let center = CGPoint(x: size.width * (0.5 + CGFloat(t.x)), y: size.height * (0.5 + CGFloat(t.y)))
        self.center = center
        var fitted = size
        if media.kind != .title && media.width > 0 && media.height > 0 && t.fit != .stretch {
            let w = CGFloat(media.width), h = CGFloat(media.height)
            let ratio: CGFloat
            switch t.fit {
            case .fill: ratio = max(size.width / w, size.height / h)
            case .original: ratio = size.width / CGFloat(max(projectWidth, 1))
            default: ratio = min(size.width / w, size.height / h)
            }
            fitted = CGSize(width: w * ratio, height: h * ratio)
        }
        let x = fitted.width * CGFloat(t.scale) / 2, y = fitted.height * CGFloat(t.scale) / 2
        let angle = CGFloat(t.rotation) * .pi / 180
        let cosine = cos(angle), sine = sin(angle)
        func corner(_ u: CGFloat, _ v: CGFloat) -> CGPoint {
            let px = center.x + u * cosine - v * sine
            let py = center.y + u * sine + v * cosine
            return CGPoint(x: px, y: py)
        }
        corners = [corner(-x, -y), corner(x, -y), corner(x, y), corner(-x, y)]
    }
}
