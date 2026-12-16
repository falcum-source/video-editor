import EditorCore
import Foundation

/// Prepared on the analysis worker. Keep only the transform to apply once the
/// recording, track and clip are verified again on the editor thread.
struct ReframePlan: Sendable {
    private enum Failure: LocalizedError {
        case noFace, noSubject
        var errorDescription: String? {
            switch self {
            case .noFace: return "No face size was detected. Turn off zoom to reframe position only."
            case .noSubject: return "No subject was detected. The existing framing is unchanged."
            }
        }
    }

    private let original: Clip
    private let transform: ClipTransform
    private let keys: ClipKeyframes

    init(in project: Project, id: UUID, found: TrackedPath, smoothness: Double, zoom: Double?,
         stabilization: StabilizationSolution? = nil) throws {
        guard let clip = project.clip(id) else { throw EditError.noSuchClip }
        let range = clip.sourceRange
        // Saliency points work for position. They have no face size for zoom.
        var subject = found.clipped(to: range.start...range.end)
        if let zoom {
            subject = TrackedPath(subject.samples.filter { $0.box.width > 0 && $0.box.height > 0 })
            guard zoom.isFinite, !subject.isEmpty else { throw Failure.noFace }
        }
        guard !subject.isEmpty else { throw Failure.noSubject }
        if let stabilization, let crop = clip.stabilization?.crop {
            subject = subject.mapped { stabilization.stabilized($0.box, at: $0.time, zoom: crop) }
        }
        var draft = project
        try draft.autoReframe(id, subject: subject, smoothness: smoothness, zoom: zoom)
        guard var placed = draft.clip(id) else { throw EditError.noSuchClip }
        // Core centres against an unturned picture at its plain scale.
        // Reproject from the same stabilised measurements, never from the
        // already shifted position. Retain Core's face zoom and smoothing.
        if clip.transform.rotation != 0 || !clip.keyframes.rotation.isEmpty ||
            (zoom == nil && !clip.keyframes.scale.isEmpty) {
            let path = subject.smoothed(seconds: Project.reframeSmoothing(smoothness))
            try Self.centre(&placed, in: draft, path: path)
        }
        original = clip
        transform = placed.transform
        keys = placed.keyframes
    }

    func apply(to project: inout Project) throws {
        guard let at = project.locate(original.id), project.clip(original.id) == original else { throw EditError.outOfRange }
        guard !project.tracks[at.track].locked else { throw EditError.trackLocked }
        project.tracks[at.track].clips[at.clip].transform = transform
        project.tracks[at.track].clips[at.clip].keyframes = keys
    }

    private struct Point {
        let time: Time
        let angle: Double
        let x: Double
        let y: Double
    }

    private static func centre(_ clip: inout Clip, in project: Project, path: TrackedPath) throws {
        let picture = project.pictureSize(of: clip), fit = project.fitScale(of: clip)
        let width = Double(project.settings.width), height = Double(project.settings.height)
        let scale = Animatable(value: clip.transform.scale, keyframes: clip.keyframes.scale)
        let turn = Animatable(value: clip.transform.rotation, keyframes: clip.keyframes.rotation)
        guard let first = path.samples.first, width > 0, height > 0 else { throw EditError.outOfRange }
        func bounded(_ value: Double, _ property: ClipProperty) -> Double {
            min(property.range.upperBound, max(property.range.lowerBound, value))
        }
        func point(_ time: Time) -> Point {
            let box = path.box(at: time) ?? first.box
            let angle = bounded(turn.value(at: time), .rotation) * .pi / 180
            let c = cos(angle), s = sin(angle)
            let zoom = bounded(scale.value(at: time), .scale)
            let w = picture.width * fit.x * zoom, h = picture.height * fit.y * zoom
            // Clamp in the upright picture's axes against the rotated output
            // rectangle. A user scale too small to fill stays centred on that axis.
            let reachX = max(0, (w - abs(c) * width - abs(s) * height) / 2)
            let reachY = max(0, (h - abs(s) * width - abs(c) * height) / 2)
            let dx = min(reachX, max(-reachX, -box.centerX * w))
            let dy = min(reachY, max(-reachY, -box.centerY * h))
            return Point(time: time, angle: angle,
                         x: bounded((c * dx - s * dy) / width, .x),
                         y: bounded((s * dx + c * dy) / height, .y))
        }

        // Stay in source time, even through reverse playback and speed ramps.
        // Span the whole clip when detections start late or finish early.
        let range = clip.sourceRange
        var times = Set(path.samples.map(\.time))
        times.insert(range.start)
        times.insert(range.end)
        for keys in [scale.keyframes, turn.keyframes] {
            for (i, key) in keys.enumerated() where key.time > range.start && key.time <= range.end {
                times.insert(key.time)
                // A hold is a jump, not a pan from the previous detection.
                if i > 0, keys[i - 1].easing == .hold || keys[i - 1].temporal?.outgoing == .hold {
                    times.insert(key.time - Time(flicks: 1))
                }
            }
        }
        var points: [Point] = []
        let tolerance = Project.trackTolerance / 2
        // Refine curved sections only. Quarter probes catch symmetric ease
        // curves and the angle guard catches complete turns between detections.
        func append(_ a: Point, _ b: Point, depth: Int) {
            let span = b.time - a.time
            if depth < 12, span.flicks > 1 {
                let middle = point(a.time + Time(flicks: span.flicks / 2))
                func deviates(_ p: Point) -> Bool {
                    let fraction = Double((p.time - a.time).flicks) / Double(span.flicks)
                    return abs(p.x - a.x - (b.x - a.x) * fraction) > tolerance ||
                           abs(p.y - a.y - (b.y - a.y) * fraction) > tolerance
                }
                if abs(b.angle - a.angle) > .pi / 4 || deviates(middle) ||
                    deviates(point(a.time + span.scaled(by: 0.25))) ||
                    deviates(point(a.time + span.scaled(by: 0.75))) {
                    append(a, middle, depth: depth + 1)
                    append(middle, b, depth: depth + 1)
                    return
                }
            }
            points.append(b)
        }
        for time in times.sorted() {
            try Task.checkCancellation()
            let next = point(time)
            if let last = points.last { append(last, next, depth: 0) }
            else { points.append(next) }
        }
        func axis(_ key: KeyPath<Point, Double>) -> (Double, [Keyframe]) {
            let values = points.map { ($0.time, $0[keyPath: key]) }
            let keys = KeyframeReducer.reduce(values, tolerance: tolerance)
            let first = keys.first?.value ?? 0
            return (first, keys.allSatisfy { abs($0.value - first) <= tolerance } ? [] : keys)
        }
        (clip.transform.x, clip.keyframes.x) = axis(\.x)
        (clip.transform.y, clip.keyframes.y) = axis(\.y)
    }
}
