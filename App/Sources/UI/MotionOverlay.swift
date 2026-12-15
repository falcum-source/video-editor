import Combine
import EditorCore
import SwiftUI
import UIKit

struct MotionPreviewLink: View {
    let model: EditorModel
    let player: PlayerEngine
    let clip: Clip
    @State private var outside: Bool?

    var body: some View {
        let range = clip.range
        VStack(spacing: 0) {
            link
            if let item = model.project.mediaItem(clip.mediaID),
               item.kind == .video || item.kind == .image || item.kind == .sequence {
                PictureLayoutButton(model: model, clip: clip).id(clip.id)
            }
            MotionPathTools(model: model, clip: clip)
            if let item = model.project.mediaItem(clip.mediaID), item.kind != .adjustment {
                MotionAnalysisButton(model: model, clip: clip, video: item.kind == .video).id("analysis-\(clip.id)")
            }
        }
        .onReceive(player.clock.$time.map { !range.contains($0) }.removeDuplicates()) { value in
            if outside != value { outside = value }
        }
    }

    @ViewBuilder private var link: some View {
        if outside ?? !clip.range.contains(player.clock.time) {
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
    let model: EditorModel
    let player: PlayerEngine

    var body: some View {
        PausedClipOverlay(model: model, player: player) { clip, item, time in
            MotionSurface(model: model, clip: clip, media: item, time: time)
                .id(clip.id)
                .clipped()
        }
    }
}

// Neither the clock nor the selection needs an observer while handles are hidden.
struct PausedClipOverlay<Content: View>: View {
    let model: EditorModel
    let player: PlayerEngine
    @ViewBuilder let overlay: (Clip, MediaItem, Time) -> Content
    @State private var playing: Bool?

    var body: some View {
        ZStack {
            if !(playing ?? player.isPlaying) {
                SelectedPicture(model: model, clock: player.clock, overlay: overlay)
            }
        }
        .onReceive(player.$isPlaying) { value in
            if playing != value { playing = value }
        }
    }
}

private struct SelectedPicture<Content: View>: View {
    @ObservedObject var model: EditorModel
    let clock: PlayheadClock
    let overlay: (Clip, MediaItem, Time) -> Content

    var body: some View {
        let project = model.project
        if let id = model.selection, let location = project.locate(id) {
            let track = project.tracks[location.track]
            let clip = track.clips[location.clip]
            if track.kind == .video, !track.locked, !track.hidden, let item = project.mediaItem(clip.mediaID) {
                PictureClock(clock: clock, clip: clip, item: item, rate: project.settings.frameRate, overlay: overlay)
            }
        }
    }
}

// Scrubbing updates only this leaf. Finding the selected clip and media stays off the clock.
private struct PictureClock<Content: View>: View {
    @ObservedObject var clock: PlayheadClock
    let clip: Clip
    let item: MediaItem
    let rate: FrameRate
    let overlay: (Clip, MediaItem, Time) -> Content

    var body: some View {
        let time = rate.snap(clock.time)
        if clip.range.contains(time) { overlay(clip, item, time) }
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
        view.updatePath(clip)
        view.accessibilityValue = clip.transform(at: time).scale.formatted(.percent.precision(.fractionLength(0)))
        view.setNeedsDisplay()
    }

    static func dismantleUIView(_ view: MotionView, coordinator: ()) {
        view.stopSampling()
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

    private struct PathTarget {
        let index: Int
        let side: KeyframeHandleSide?
        let point: CGPoint
    }
    private var target: PathTarget?
    private var pathClip: Clip?
    private var dots: [PathPoint] = []
    private var sampling: Task<Void, Never>?

    func stopSampling() { sampling?.cancel() }

    // Scrubbing changes the current frame but leaves the path unchanged. Only sample again after
    // an edit, and keep expensive position evaluation off the UI thread on long recordings.
    func updatePath(_ clip: Clip) {
        let next = clip.keyframes.motionPath != nil ? clip : nil
        guard next != pathClip else { return }
        pathClip = next
        sampling?.cancel()
        dots = []
        guard let next, next.keyframes.followsMotionPath,
              let first = next.keyframes.x.first, let last = next.keyframes.x.last else { return }
        let rate = model.project.settings.frameRate
        sampling = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            let points = await Self.sample(next, rate, first.time, last.time)
            guard !Task.isCancelled else { return }
            self?.dots = points
            self?.setNeedsDisplay()
        }
    }

    nonisolated private static func sample(_ clip: Clip, _ rate: FrameRate, _ first: Time, _ last: Time) async -> [PathPoint] {
        let a = clip.timelineTime(atSource: first), b = clip.timelineTime(atSource: last)
        var t = rate.ceil(max(clip.start, min(a, b)))
        let end = min(clip.end, max(a, b))
        let step = rate.frame.scaled(by: max(1, ceil((end - t).seconds / rate.frame.seconds / 400)))
        var result: [PathPoint] = []
        while t <= end && !Task.isCancelled {
            let frame = clip.transform(at: t)
            result.append(PathPoint(x: frame.x, y: frame.y))
            t += step
        }
        return result
    }

    private func screen(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: (0.5 + CGFloat(x)) * bounds.width, y: (0.5 + CGFloat(y)) * bounds.height)
    }

    // Match the exact cubic control points used for playback. Frame dots may still be loading.
    @discardableResult
    private func pathTargets(draw: Bool) -> [PathTarget] {
        guard let clip = pathClip, clip.keyframes.followsMotionPath else { return [] }
        let keys = clip.keyframes
        var hits: [PathTarget] = []
        let curve = UIBezierPath(), lines = UIBezierPath()
        var previous = CGPoint.zero
        for i in keys.x.indices {
            let x = keys.x[i].value, y = keys.y[i].value
            let p = screen(x, y)
            let s = keys.x[i].spatial ?? SpatialTangents(interpolation: .linear)
            let incoming = s.interpolation == .linear ? p : screen(x + s.inX, y + s.inY)
            let outgoing = s.interpolation == .linear ? p : screen(x + s.outX, y + s.outY)
            if i == 0 { curve.move(to: p) }
            else { curve.addCurve(to: p, controlPoint1: previous, controlPoint2: incoming) }
            previous = outgoing
            guard (clip.start...clip.end).contains(clip.timelineTime(atSource: keys.x[i].time)) else { continue }
            hits.append(PathTarget(index: i, side: nil, point: p))
            func handle(_ q: CGPoint, _ side: KeyframeHandleSide) {
                guard hypot(q.x - p.x, q.y - p.y) >= 5 else { return }
                lines.move(to: p)
                lines.addLine(to: q)
                hits.append(PathTarget(index: i, side: side, point: q))
            }
            if i > 0 { handle(incoming, .incoming) }
            if i + 1 < keys.x.count { handle(outgoing, .outgoing) }
        }
        guard draw else { return hits }
        UIColor.black.withAlphaComponent(0.65).setStroke()
        curve.lineWidth = 4
        curve.stroke()
        UIColor.systemCyan.setStroke()
        curve.lineWidth = 2
        curve.stroke()
        UIColor.white.setFill()
        let marks = UIBezierPath()
        for dot in dots {
            let p = screen(dot.x, dot.y)
            marks.append(UIBezierPath(ovalIn: CGRect(x: p.x - 1.5, y: p.y - 1.5, width: 3, height: 3)))
        }
        marks.fill()
        UIColor.systemYellow.setStroke()
        lines.stroke()
        UIColor.black.setStroke()
        for hit in hits.reversed() {
            let p = hit.point
            let handle = hit.side != nil
            let r: CGFloat = handle ? 5 : 7
            let box = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
            let mark = handle ? UIBezierPath(ovalIn: box) : UIBezierPath(roundedRect: box, cornerRadius: 3)
            (handle ? UIColor.systemYellow : UIColor.systemCyan).setFill()
            mark.fill()
            mark.stroke()
        }
        return hits
    }

    private func moveTarget(_ hit: PathTarget, by delta: CGPoint, clip: Clip) {
        // Roving can change a point's time during the same drag. Follow its index.
        guard clip.keyframes.x.indices.contains(hit.index) else { return }
        let when = clip.timelineTime(atSource: clip.keyframes.x[hit.index].time)
        let point = PathPoint(x: Double((hit.point.x + delta.x) / bounds.width - 0.5),
                              y: Double((hit.point.y + delta.y) / bounds.height - 0.5))
        if !editing {
            model.beginDrag()
            editing = true
        }
        if let side = hit.side {
            model.setMotionPathTangent(of: clipID, at: when, side: side, to: point)
        } else {
            model.moveMotionPathPoint(of: clipID, at: when, to: point)
        }
    }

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
        pathTargets(draw: true)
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
        guard target == nil else { return }
        fingers.append(contentsOf: touches.prefix(2 - fingers.count))
        previous = fingers.map { $0.location(in: self) }
        if let p = previous.first {
            if fingers.count == 1 {
                func distance(_ h: PathTarget) -> CGFloat { hypot(h.point.x - p.x, h.point.y - p.y) }
                target = pathTargets(draw: false).filter { distance($0) <= 22 }.min { distance($0) < distance($1) }
            }
            resizing = fingers.count == 1 && frame.corners.contains { hypot($0.x - p.x, $0.y - p.y) <= 32 }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let frame = picture, let clip = model.selectedClip, !previous.isEmpty,
              bounds.width > 0, bounds.height > 0, editing == model.isDragging else { return }
        let points = fingers.map { $0.location(in: self) }
        if let target, let p = points.first {
            let delta = CGPoint(x: p.x - previous[0].x, y: p.y - previous[0].y)
            if editing || hypot(delta.x, delta.y) > 2 { moveTarget(target, by: delta, clip: clip) }
            return
        }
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
        let hit = target
        target = nil
        guard editing else {
            if !cancel, let hit, let clip = pathClip, clip.keyframes.x.indices.contains(hit.index) {
                let frame = model.project.settings.frameRate.frame
                let requested = clip.timelineTime(atSource: clip.keyframes.x[hit.index].time)
                model.editorSeek(requested.clamped(clip.start, clip.end - frame))
            }
            return
        }
        editing = false
        if cancel { model.cancelDrag() } else { model.endDrag(hit == nil ? "Transform clip" : "Motion path") }
    }
}
