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
    private let originalTracks: [Track]
    private var moving: [UUID] = []
    private var selectionPoints: [Time]?
    private let kind: TrackKind
    private let points: [Time]
    private let scale: TimelineScale

    init?(mode: Mode, id: UUID, origin: CGPoint, project: Project, scale: TimelineScale, playhead: Time) {
        guard let location = project.locate(id) else { return nil }
        let track = project.tracks[location.track]
        guard !track.locked else { return nil }
        self.mode = mode
        self.origin = origin
        self.scale = scale
        originalTracks = project.tracks
        clip = track.clips[location.clip]
        originalTrack = track.id
        kind = track.kind
        points = project.snapPoints(ignoring: id, extra: [scale.rate.snap(playhead)])
    }

    func accepts(_ track: Track) -> Bool { track.kind == kind && !track.locked }

    // Only the clips changing under the finger get ghosts. Their old edges and
    // audio beats must not attract the selection back to its starting position.
    mutating func prepare(in project: Project, selected: [UUID], playhead: Time, beats: Bool) -> Set<UUID> {
        let own = clip.groupID == nil ? project.linkedClips(of: clip.id) : project.groupedClips(of: clip.id)
        let affected: Set<UUID>
        switch mode {
        case .move:
            if selected.contains(clip.id), selected.count > own.count { moving = selected }
            affected = Set(moving.isEmpty ? own.map(\.id) : moving)
        case .start, .end:
            let edge: KeyPath<Clip, Time> = mode == .start ? \.start : \.end
            let times = own.map { $0[keyPath: edge] }
            let outer = mode == .start ? times.min() : times.max()
            let members = clip[keyPath: edge] == outer ? own : project.linkedClips(of: clip.id)
            affected = Set(members.filter { $0[keyPath: edge] == clip[keyPath: edge] }.map(\.id))
        }
        if affected.count > 1, clip.groupID != nil || !moving.isEmpty {
            var stationary = project
            for t in stationary.tracks.indices {
                stationary.tracks[t].clips.removeAll { affected.contains($0.id) }
            }
            selectionPoints = stationary.snapPoints(extra: [scale.rate.snap(playhead)], beats: beats)
        }
        return affected
    }

    func target(at x: CGFloat) -> Time {
        let delta = Time(seconds: Double((x - origin.x) / scale.pointsPerSecond))
        let original = mode == .end ? clip.end : clip.start
        guard delta != .zero else { return original }
        let intended = max(Time.zero, original + delta)
        let tolerance = Time(seconds: Double(8 / scale.pointsPerSecond))
        let points = selectionPoints ?? self.points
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
        try applySelection(to: &project, track: track, time: time)
    }

    private func applySelection(to project: inout Project, track: UUID, time: Time) throws {
        // Recompute from the grab so a trim can't change which clips share the
        // outer edge, and reversing it restores the original fades and timing.
        project.tracks = originalTracks
        switch mode {
        case .move where !moving.isEmpty:
            let lanes = originalTracks.filter { $0.kind == kind }.map(\.id)
            guard let from = lanes.firstIndex(of: originalTrack), let to = lanes.firstIndex(of: track) else {
                throw EditError.noSuchTrack
            }
            try project.move(clips: moving, by: time - clip.start, videoTracks: kind == .video ? to - from : 0,
                             audioTracks: kind == .audio ? to - from : 0, mode: .nearestFree)
        case .move: try project.moveGrouped(clip.id, toTrack: track, start: time)
        // Avoid expanding the entire project selection on every ordinary trim.
        case .start where clip.groupID == nil: try project.trimStart(clip.id, to: time)
        case .end where clip.groupID == nil: try project.trimEnd(clip.id, to: time)
        case .start: try project.trimGroupStart(clip.id, to: time)
        case .end: try project.trimGroupEnd(clip.id, to: time)
        }
    }
}
