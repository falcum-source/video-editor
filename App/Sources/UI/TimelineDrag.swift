import EditorCore
import Foundation

enum TimelineTool: String, CaseIterable {
    case select = "Select", ripple = "Ripple", roll = "Roll", slip = "Slip", slide = "Slide"
    case splitEdit = "J/L cut"

    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .ripple: return "arrow.right.to.line"
        case .roll: return "arrow.left.and.right"
        case .slip: return "film"
        case .slide: return "rectangle.center.inset.filled"
        case .splitEdit: return "scissors"
        }
    }

    var instruction: String {
        switch self {
        case .select: return "Trim an edge or hold a clip to move it"
        case .ripple: return "Trim an edge and shift later clips"
        case .roll: return "Move the cut between touching clips"
        case .slip: return "Change the source frames inside a clip"
        case .slide: return "Move a clip and trim its neighbours"
        case .splitEdit: return "Trim one edge and unlink sound from picture"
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
    private var moving: [UUID] = []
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

    func accepts(_ track: Track) -> Bool { track.kind == kind && !track.locked }

    func members(in project: Project, selected: [UUID]) -> [UUID] {
        if selected.contains(clip.id) { return selected }
        // With neither relation there is no closure to expand.
        if clip.linkID == nil && clip.groupID == nil { return [clip.id] }
        return project.selectionClosure([clip.id])
    }

    // Freeze one snap list before the first edit. Core already excludes
    // a whole link, including its beats. Only larger selections or partial
    // groups need a snapshot with the individual moving clips removed.
    mutating func prepare(in project: Project, selected: [UUID], playhead: Time, beats: Bool) -> Set<UUID> {
        let affected = movingIDs(in: project, selected: selected)
        guard tool != .slip else { return affected }
        let extra = [scale.rate.snap(playhead)]
        if tool == .select, affected.count > 1, clip.groupID != nil || !moving.isEmpty,
           clip.linkID == nil || Set(project.linkedClips(of: clip.id).map(\.id)) != affected {
            var stationary = project
            for t in stationary.tracks.indices where project.tracks[t].clips.contains(where: { affected.contains($0.id) }) {
                stationary.tracks[t].clips.removeAll { affected.contains($0.id) }
            }
            points = stationary.snapPoints(extra: extra, beats: beats)
        } else {
            points = project.snapPoints(ignoring: clip.id, extra: extra, beats: beats)
        }
        return affected
    }

    private mutating func movingIDs(in project: Project, selected: [UUID]) -> Set<UUID> {
        if tool == .splitEdit { return [clip.id] }
        guard tool == .select else { return Set(project.linkedClips(of: clip.id).map(\.id)) }
        let affected: Set<UUID>
        switch mode {
        case .move:
            let ids = members(in: project, selected: selected)
            if ids.count > 1 { moving = ids }
            affected = Set(ids)
        case .start, .end:
            let own = clip.groupID == nil ? project.linkedClips(of: clip.id) : project.groupedClips(of: clip.id)
            let edge: KeyPath<Clip, Time> = mode == .start ? \.start : \.end
            let times = own.map { $0[keyPath: edge] }
            let outer = mode == .start ? times.min() : times.max()
            let members = clip[keyPath: edge] == outer ? own : project.linkedClips(of: clip.id)
            affected = Set(members.filter { $0[keyPath: edge] == clip[keyPath: edge] }.map(\.id))
        }
        return affected
    }

    mutating func prepareCopy(snappingTo points: [Time]) {
        // Originals stay put while copying. Their edges are useful snap targets.
        self.points = points
    }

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

    // Subframe finger motion, including motion within the snap tolerance,
    // needs no new edit until the destination or the snapped time changes.
    struct Preview: Equatable {
        let track: UUID
        let time: Time
        let valid: Bool
    }

    func preview(at x: CGFloat, destination: Track?) -> Preview {
        let moving = tool == .select && mode == .move
        return Preview(track: moving ? destination?.id ?? originalTrack : originalTrack,
                       time: target(at: x), valid: !moving || destination.map(accepts) == true)
    }

    func apply(to project: inout Project, track: UUID, x: CGFloat) throws {
        try apply(to: &project, track: track, time: target(at: x))
    }

    func apply(to project: inout Project, track: UUID, time: Time) throws {
        // Restoring the grabbed tracks keeps shared edges and fades stable when reversing a drag.
        project.tracks = baseline
        switch tool {
        case .splitEdit:
            try Self.trimOneEdge(in: &project, clip: clip, start: mode == .start, to: time)
        case .ripple:
            if mode == .start { try project.rippleTrimStart(clip.id, to: time) }
            else { try project.rippleTrimEnd(clip.id, to: time) }
        case .roll:
            guard let rollLeft else { throw EditError.noEditPoint }
            try project.roll(rollLeft, to: time)
        case .slip: try project.slip(clip.id, by: time)
        case .slide: try project.slide(clip.id, toStart: time)
        case .select: try applySelection(to: &project, track: track, time: time)
        }
    }

    static func trimOneEdge(in project: inout Project, clip: Clip, start: Bool, to time: Time) throws {
        // Dragging back onto the original edge must restore the original link.
        guard time != (start ? clip.start : clip.end) else { return }
        if let link = clip.linkID, project.tracks.contains(where: { track in
            track.locked && track.clips.contains { $0.linkID == link }
        }) { throw EditError.trackLocked }
        try project.trimEdgeAlone(clip.id, atStart: start, to: time)
    }

    private func applySelection(to project: inout Project, track: UUID, time: Time) throws {
        switch mode {
        case .move where !moving.isEmpty:
            let lanes = baseline.filter { $0.kind == kind }.map(\.id)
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
