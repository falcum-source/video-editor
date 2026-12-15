import EditorCore
import SwiftUI
import UIKit

struct MotionPreviewLink: View {
    let model: EditorModel
    @ObservedObject var player: PlayerEngine
    let clip: Clip

    var body: some View {
        if !clip.range.contains(player.time) {
            Button {
                player.pause()
                model.editorSeek(clip.start)
            } label: {
                Text("Show clip in preview").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(StudioButton())
        }
    }
}

struct MotionOverlay: View {
    @ObservedObject var model: EditorModel
    @ObservedObject var player: PlayerEngine

    var body: some View {
        let project = model.project
        let time = project.settings.frameRate.snap(player.time)
        if !player.isPlaying, let clip = model.selectedClip, clip.range.contains(time),
           let location = project.locate(clip.id), let media = project.mediaItem(clip.mediaID) {
            let track = project.tracks[location.track]
            if track.kind == .video && !track.locked && !track.hidden {
                MotionSurface(model: model, clip: clip, media: media, time: time)
                    .id(clip.id)
                    .clipped()
            }
        }
    }
}

private struct MotionSurface: UIViewRepresentable {
    let model: EditorModel
    let clip: Clip
    let media: MediaItem
    let time: Time

    func makeUIView(context: Context) -> MotionView {
        MotionView(model: model, clipID: clip.id, media: media)
    }

    func updateUIView(_ view: MotionView, context: Context) {
        view.time = time
        view.accessibilityValue = clip.transform(at: time).scale.formatted(.percent.precision(.fractionLength(0)))
        view.setNeedsDisplay()
    }

    static func dismantleUIView(_ view: MotionView, coordinator: ()) {
        view.finish(cancel: true)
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

private final class MotionView: UIView {
    let model: EditorModel
    let clipID: UUID
    let media: MediaItem
    var time = Time.zero
    private var fingers: [UITouch] = []
    private var previous: [CGPoint] = []
    private var resizing = false
    private var editing = false

    init(model: EditorModel, clipID: UUID, media: MediaItem) {
        self.model = model
        self.clipID = clipID
        self.media = media
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        isOpaque = false
        contentMode = .redraw
        isAccessibilityElement = true
        accessibilityIdentifier = "motion.preview"
        accessibilityLabel = "Clip position and scale"
        accessibilityHint = "Drag to move, drag a corner to scale, or pinch and turn with two fingers. Exact values are in Effect Controls."
        accessibilityTraits = .adjustable
    }

    required init?(coder: NSCoder) { return nil }

    private var picture: MotionFrame? {
        guard model.selection == clipID, let clip = model.selectedClip else { return nil }
        return MotionFrame(size: bounds.size, media: media, projectWidth: model.project.settings.width,
                           transform: clip.transform(at: time))
    }

    override func draw(_ rect: CGRect) {
        guard let frame = picture else { return }
        let outline = UIBezierPath()
        outline.move(to: frame.corners[0])
        for corner in frame.corners.dropFirst() { outline.addLine(to: corner) }
        outline.close()
        UIColor.systemCyan.setStroke()
        outline.lineWidth = 2
        outline.stroke()
        UIColor.white.setFill()
        for corner in frame.corners {
            let handle = UIBezierPath(ovalIn: CGRect(x: corner.x - 7, y: corner.y - 7, width: 14, height: 14))
            handle.lineWidth = 2
            handle.fill()
            handle.stroke()
        }
    }

    override func accessibilityIncrement() { scale(by: 0.05) }
    override func accessibilityDecrement() { scale(by: -0.05) }

    private func scale(by delta: Double) {
        guard !model.isDragging, let clip = model.selectedClip else { return }
        ClipValues.apply([.scale: clip.transform(at: time).scale + delta], to: clipID, at: time,
                         name: "Scale", model: model)
    }

    // One touch can become two and back again without splitting the undo step.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard editing || !model.isDragging, let frame = picture else { return }
        fingers.append(contentsOf: touches.prefix(2 - fingers.count))
        previous = fingers.map { $0.location(in: self) }
        if let p = previous.first {
            resizing = fingers.count == 1 && frame.corners.contains { hypot($0.x - p.x, $0.y - p.y) <= 32 }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let frame = picture, let clip = model.selectedClip, !previous.isEmpty,
              bounds.width > 0, bounds.height > 0, editing == model.isDragging else { return }
        let points = fingers.map { $0.location(in: self) }
        defer { previous = points }
        let t = clip.transform(at: time)
        var values: [ClipProperty: Double] = [:]
        if points.count == 2 || resizing {
            let old = previous.count == 2 ? previous[1] : frame.center
            let new = points.count == 2 ? points[1] : frame.center
            let x = previous[0].x - old.x, y = previous[0].y - old.y
            let u = points[0].x - new.x, v = points[0].y - new.y
            guard hypot(x, y) > 2, hypot(u, v) > 2 else { return }
            values[.scale] = t.scale * Double(hypot(u, v) / hypot(x, y))
            if points.count == 2 {
                let turn = atan2(x * v - y * u, x * u + y * v)
                values[.rotation] = t.rotation + Double(turn) * 180 / .pi
            }
        } else {
            values[.x] = t.x + Double((points[0].x - previous[0].x) / bounds.width)
            values[.y] = t.y + Double((points[0].y - previous[0].y) / bounds.height)
        }
        if !editing {
            model.beginDrag()
            editing = true
        }
        ClipValues.apply(values, to: clipID, at: time, name: "Transform clip", model: model)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        fingers.removeAll { touches.contains($0) }
        previous = fingers.map { $0.location(in: self) }
        if fingers.isEmpty { finish(cancel: false) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finish(cancel: true)
    }

    func finish(cancel: Bool) {
        fingers.removeAll()
        previous.removeAll()
        guard editing else { return }
        editing = false
        if cancel { model.cancelDrag() } else { model.endDrag("Transform clip") }
    }
}
