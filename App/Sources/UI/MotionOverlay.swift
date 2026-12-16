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
    let clock: PlayheadClock
    let clip: Clip
    let item: MediaItem
    let rate: FrameRate
    let overlay: (Clip, MediaItem, Time) -> Content

    @State private var displayed: Time?

    var body: some View {
        let range = clip.range
        let frames = clock.$time.map { [rate] tick -> Time? in
            let time = rate.snap(tick)
            return range.contains(time) ? time : nil
        }.removeDuplicates()
        let time = displayed ?? rate.snap(clock.time)
        return ZStack {
            if range.contains(time) { overlay(clip, item, time) }
        }
        .onReceive(frames) { if displayed != $0 { displayed = $0 } }
    }
}

private struct MotionSurface: UIViewRepresentable {
    let model: EditorModel
    let clip: Clip
    let media: MediaItem
    let time: Time

    func makeUIView(context: Context) -> MotionView {
        MotionView(model: model, clipID: clip.id)
    }

    func updateUIView(_ view: MotionView, context: Context) {
        view.update(clip, media: media, time: time, settings: model.project.settings)
    }

    static func dismantleUIView(_ view: MotionView, coordinator: ()) {
        view.stopSampling()
        view.finish(cancel: true)
    }
}

private final class MotionView: UIView {
    let model: EditorModel
    let clipID: UUID
    private var display: MotionDisplay?
    private var time = Time.zero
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
    // The path stays fixed while the outline follows the selected frame.
    // Only allocate a transparent backing store for clips that have a path.
    private final class PathArtwork: UIView {
        weak var owner: MotionView?
        override func draw(_ rect: CGRect) { owner?.pathTargets(draw: true) }
    }

    private var artwork: PathArtwork?
    private var pathClip: Clip?
    private var pathRate: FrameRate?
    private var dots: [PathPoint] = []
    private var sampling: Task<Void, Never>?

    func stopSampling() { sampling?.cancel() }

    func update(_ clip: Clip, media: MediaItem, time: Time, settings: ProjectSettings) {
        // Even when the outline is stationary, a new gesture must key the
        // current frame. The readout and drawing share one transform.
        self.time = time
        updatePath(clip, rate: settings.frameRate)
        let next = MotionDisplay(clip: clip, time: time, media: media, projectWidth: settings.width)
        guard display != next else { return }
        if display?.transform.scale != next.transform.scale {
            accessibilityValue = next.transform.scale.formatted(.percent.precision(.fractionLength(0)))
        }
        display = next
        setNeedsDisplay()
    }

    // Scrubbing changes the current frame but leaves the path unchanged. Only sample again after
    // an edit, and keep expensive position evaluation off the UI thread on long recordings.
    private func updatePath(_ clip: Clip, rate: FrameRate) {
        let next = clip.keyframes.motionPath != nil ? clip : nil
        guard next != pathClip || rate != pathRate else { return }
        pathRate = rate
        pathClip = next
        sampling?.cancel()
        dots = []
        guard let next, next.keyframes.followsMotionPath,
              let first = next.keyframes.x.first, let last = next.keyframes.x.last else {
            artwork?.removeFromSuperview()
            artwork = nil
            return
        }
        if artwork == nil {
            let layerView = PathArtwork(frame: bounds)
            layerView.owner = self
            layerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            layerView.contentMode = .redraw
            layerView.isOpaque = false
            layerView.isUserInteractionEnabled = false
            layerView.accessibilityElementsHidden = true
            addSubview(layerView)
            artwork = layerView
        }
        artwork?.setNeedsDisplay()
        sampling = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return }
            let points = await Self.sample(next, rate, first.time, last.time)
            guard !Task.isCancelled else { return }
            self?.dots = points
            self?.artwork?.setNeedsDisplay()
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
        guard artwork != nil, let clip = pathClip else { return [] }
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

    init(model: EditorModel, clipID: UUID) {
        self.model = model
        self.clipID = clipID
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
        guard model.selection == clipID, let display else { return nil }
        return MotionFrame(size: bounds.size, media: display.media, projectWidth: display.projectWidth,
                           transform: display.transform)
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
        guard !model.isDragging, let clip = model.selectedClip, clip.id == clipID else { return }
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
        guard let display, let clip = model.selectedClip, clip.id == clipID, !previous.isEmpty,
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
            // Touch events can outpace SwiftUI. Use the latest committed
            // transform for incremental edits, never the previous paint.
            let frame = MotionFrame(size: bounds.size, media: display.media, projectWidth: display.projectWidth,
                                    transform: t)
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
