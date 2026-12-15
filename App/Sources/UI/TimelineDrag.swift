import EditorCore
import Foundation

enum TimelineTool: String, CaseIterable {
    case select = "Select", ripple = "Ripple", roll = "Roll", slip = "Slip", slide = "Slide"

    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .ripple: return "arrow.right.to.line"
        case .roll: return "arrow.left.and.right"
        case .slip: return "film"
        case .slide: return "rectangle.center.inset.filled"
        }
    }

    var instruction: String {
        switch self {
        case .select: return "Trim an edge or hold a clip to move it"
        case .ripple: return "Trim an edge and shift later clips"
        case .roll: return "Move the cut between touching clips"
        case .slip: return "Change the source frames inside a clip"
        case .slide: return "Move a clip and trim its neighbours"
        }
    }

    var usesBody: Bool { self == .slip || self == .slide }
}

/// Translate from the original grab point, even when a neighbour stops the clip early.
struct TimelineDrag {
    enum Mode: String {
        case move = "Move clip"
        case start = "Trim start"
        case end = "Trim end"
    }

    let mode: Mode
    let tool: TimelineTool
    let rollLeft: UUID?
    private let baseline: [Track]
    var name: String { tool == .select ? mode.rawValue : tool.rawValue }
    let clip: Clip
    let origin: CGPoint
    let originalTrack: UUID
    private let kind: TrackKind
    private var points: [Time]
    private let scale: TimelineScale

    init?(mode: Mode, id: UUID, origin: CGPoint, project: Project, scale: TimelineScale, playhead: Time,
          tool: TimelineTool = .select) {
        guard let location = project.locate(id) else { return nil }
        let track = project.tracks[location.track]
        guard !track.locked else { return nil }
        self.tool = tool
        self.mode = mode
        baseline = project.tracks
        if tool == .roll {
            let left = location.clip - (mode == .start ? 1 : 0)
            guard track.clips.indices.contains(left), track.clips.indices.contains(left + 1),
                  track.clips[left].end == track.clips[left + 1].start else { return nil }
            rollLeft = track.clips[left].id
        } else {
            rollLeft = nil
        }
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
        if tool == .slip { return scale.rate.snap(delta) }
        let original = mode == .end ? clip.end : clip.start
        guard delta != .zero else { return original }
        // A ripple can reveal earlier source frames even at the start of the timeline.
        let intended = tool == .ripple && mode == .start ? original + delta : max(Time.zero, original + delta)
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
        // A slide can close a gap. Recompute from the original tracks so reversing the
        // drag restores that gap, fades and source frames without accumulating trims.
        if tool != .select { project.tracks = baseline }
        switch tool {
        case .ripple:
            if mode == .start { try project.rippleTrimStart(clip.id, to: time) }
            else { try project.rippleTrimEnd(clip.id, to: time) }
        case .roll:
            guard let rollLeft else { throw EditError.noEditPoint }
            try project.roll(rollLeft, to: time)
        case .slip: try project.slip(clip.id, by: time)
        case .slide: try project.slide(clip.id, toStart: time)
        case .select:
            switch mode {
            case .move: try project.move(clip.id, toTrack: track, start: time)
            case .start: try project.trimStart(clip.id, to: time)
            case .end: try project.trimEnd(clip.id, to: time)
            }
        }
    }
}
