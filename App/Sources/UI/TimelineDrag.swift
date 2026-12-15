import EditorCore
import Foundation

/// Translate from the original grab point, even when a neighbour stops the clip early.
struct TimelineDrag {
    enum Mode: String {
        case move = "Move clip"
        case start = "Trim start"
        case end = "Trim end"
    }

    let mode: Mode
    let clip: Clip
    let origin: CGPoint
    let originalTrack: UUID
    private let kind: TrackKind
    private var points: [Time]
    private let scale: TimelineScale

    init?(mode: Mode, id: UUID, origin: CGPoint, project: Project, scale: TimelineScale, playhead: Time) {
        guard let location = project.locate(id) else { return nil }
        let track = project.tracks[location.track]
        guard !track.locked else { return nil }
        self.mode = mode
        self.origin = origin
        self.scale = scale
        clip = track.clips[location.clip]
        originalTrack = track.id
        kind = track.kind
        points = [scale.rate.snap(playhead)]
    }

    // Freeze the editor’s snap list once, before the first movement changes the timeline.
    func snapping(using snapPoints: (UUID?, [Time]) -> [Time]) -> Self {
        var drag = self
        drag.points = snapPoints(clip.id, points)
        return drag
    }

    func accepts(_ track: Track) -> Bool { track.kind == kind && !track.locked }

    func target(at x: CGFloat) -> Time {
        let delta = Time(seconds: Double((x - origin.x) / scale.pointsPerSecond))
        let original = mode == .end ? clip.end : clip.start
        guard delta != .zero else { return original }
        let intended = max(Time.zero, original + delta)
        let tolerance = Time(seconds: Double(8 / scale.pointsPerSecond))
        var best = Project.snap(intended, to: points, tolerance: tolerance)
        if mode == .move, let end = Project.snap(intended + clip.duration, to: points, tolerance: tolerance) {
            let start = end - clip.duration
            if start >= .zero && (best.map { abs((start - intended).flicks) < abs(($0 - intended).flicks) } ?? true) {
                best = start
            }
        }
        // A very short clip must still have a reachable one-frame trim.
        if mode == .start, let best, best >= clip.end { return scale.rate.snap(intended) }
        if mode == .end, let best, best <= clip.start { return scale.rate.snap(intended) }
        return scale.rate.snap(best ?? intended)
    }

    func apply(to project: inout Project, track: UUID, x: CGFloat) throws {
        let time = target(at: x)
        switch mode {
        case .move: try project.move(clip.id, toTrack: track, start: time)
        case .start: try project.trimStart(clip.id, to: time)
        case .end: try project.trimEnd(clip.id, to: time)
        }
    }
}
